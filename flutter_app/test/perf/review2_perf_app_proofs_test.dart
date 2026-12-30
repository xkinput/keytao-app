import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart';
import 'package:keytao/src/ui/features/input/scheme_view.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/theme_ink_text.dart';
import 'package:material_ui/material_ui.dart';

import '../screenshots/shots.dart' show ShotController, ShotCore;
import '../skin_fixture.dart' show SkinCore;

void _useMock(RustLibApi api) {
  if (RustLib.instance.initialized) RustLib.dispose();
  RustLib.initMock(api: api);
}

class _SchemeUpdatePollCore extends ShotCore {
  Completer<List<SchemeUpdateDto>>? updatesGate;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreListInstalledPackages => Future.value(
          const <InstalledPackageDto>[],
        ),
        #crateApiCoreLibjdStatus => Future.value(
          const LibjdStatusDto(available: false),
        ),
        #crateApiCoreCheckSchemeUpdates =>
          updatesGate?.future ?? Future.value(const <SchemeUpdateDto>[]),
        _ => super.noSuchMethod(invocation),
      };
}

class _PackageLogoRefreshCore extends ShotCore {
  _PackageLogoRefreshCore(this.otherLogoPath);
  final String otherLogoPath;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreInputEngineEnabled => Future.value(true),
        #crateApiCoreCheckLocalSchema => Future.value(
          const LocalSchemaDto(
            installed: true,
            deployed: true,
            buildAvailable: true,
            version: '1.0',
            schemas: ['keytao'],
            installedScheme: 'keytao',
          ),
        ),
        #crateApiCoreListInstalledPackages => Future.value([
          const InstalledPackageDto(
            schemeKey: 'keytao',
            version: '1.0',
            active: true,
            hasPackageZip: true,
          ),
          InstalledPackageDto(
            schemeKey: 'xmjd',
            version: '1.0',
            active: false,
            hasPackageZip: true,
            logoPath: otherLogoPath,
          ),
        ]),
        #crateApiCoreIsolatedPackages => Future.value(
          const <IsolatedPackageDto>[],
        ),
        #crateApiCoreLibjdStatus => Future.value(
          const LibjdStatusDto(available: false),
        ),
        #crateApiCoreGetSchemas => Future.value(
          const SchemaListDto(
            current: 'keytao',
            schemas: [SchemaDto(id: 'keytao', name: '键道6')],
          ),
        ),
        #crateApiCoreGetSchemaSwitches => Future.value(
          const <SchemaSwitchDto>[],
        ),
        #crateApiCoreActiveSchemaLogoPath => Future.value(null),
        _ => super.noSuchMethod(invocation),
      };
}

class _Words20kCore extends ShotCore {
  final List<UserWordDto> words = List.generate(
    20000,
    (i) => UserWordDto(id: i + 1, word: '自造词条$i', code: 'zz$i'),
  );
  late final List<UserWordComparisonDto> comparisons = [
    for (final w in words)
      UserWordComparisonDto(
        entry: w,
        status: 'new',
        words: const [],
        codes: const [],
      ),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreListUserWords => Future.value(words),
        #crateApiCoreCompareUserWords => Future.value(comparisons),
        #crateApiCoreAccountPendingWords => Future.value('[]'),
        _ => super.noSuchMethod(invocation),
      };
}

Future<({int diffPixels, int maxChannelDiff})> _diffKeys(
  GlobalKey aKey,
  GlobalKey bKey,
) async {
  final aRo = aKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final bRo = bKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final imgA = await aRo.toImage(pixelRatio: 1.0);
  final imgB = await bRo.toImage(pixelRatio: 1.0);
  try {
    final bytesA = (await imgA.toByteData(format: ui.ImageByteFormat.rawRgba))!
        .buffer
        .asUint8List();
    final bytesB = (await imgB.toByteData(format: ui.ImageByteFormat.rawRgba))!
        .buffer
        .asUint8List();
    var diffPx = 0;
    var maxCh = 0;
    for (var i = 0; i < bytesA.length; i += 4) {
      final m = math.max(
        math.max((bytesA[i] - bytesB[i]).abs(), (bytesA[i + 1] - bytesB[i + 1]).abs()),
        math.max((bytesA[i + 2] - bytesB[i + 2]).abs(), (bytesA[i + 3] - bytesB[i + 3]).abs()),
      );
      if (m > 2) {
        diffPx++;
        if (m > maxCh) maxCh = m;
      }
    }
    return (diffPixels: diffPx, maxChannelDiff: maxCh);
  } finally {
    imgA.dispose();
    imgB.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    if (RustLib.instance.initialized) RustLib.dispose();
  });

  // R2-Proof 1 (Q1): refreshSchemeUpdates omits _changed() for schemeUpdatesLoading,
  // leaving schemeLibraryRefreshing stuck spinning in UI when zero updates exist.
  test('R2-Proof 1 (Q1): refreshSchemeUpdates notifies listeners when schemeUpdatesLoading starts and ends with no changes', () async {
    final api = _SchemeUpdatePollCore();
    _useMock(api);
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    c.installedPackages = const [];
    c.schemeUpdates = const [];

    final observedRefreshing = <bool>[];
    c.addListener(() => observedRefreshing.add(c.schemeLibraryRefreshing));

    api.updatesGate = Completer<List<SchemeUpdateDto>>();
    final pending = c.refreshSchemeUpdates(retryMissingAddonVersions: false);
    expect(c.schemeLibraryRefreshing, isTrue);
    expect(
      observedRefreshing,
      contains(true),
      reason: 'UI must be notified when schemeUpdatesLoading becomes true',
    );

    api.updatesGate!.complete(const []);
    await pending;
    expect(c.schemeLibraryRefreshing, isFalse);
    expect(
      observedRefreshing.isNotEmpty ? observedRefreshing.last : null,
      isFalse,
      reason: 'UI must be notified when schemeUpdatesLoading returns to false so spinner clears',
    );
  });

  // R2-Proof 2 (Q1): Phone SchemeCard bottom sheet (_PackageMenu._openSheet)
  // listens only to controller, not progressListenable, so download progress freezes.
  testWidgets('R2-Proof 2 (Q1): phone SchemeCard detail sheet updates live on progressListenable ticks', (
    tester,
  ) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.ios);
    addTearDown(c.dispose);
    c.installingSchemeKey = 'keytao';
    c.receiveInstallProgressForTest(
      const InstallProgressDto(
        stage: 'downloading',
        percent: 15,
        message: '下载中 15%',
      ),
    );

    tester.view
      ..devicePixelRatio = 1.0
      ..physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.ios,
        scheme: UiColorSchemeDto.light,
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 180,
              child: SchemeCard(
                controller: c,
                view: (_) => SchemeView(
                  schemeKey: 'keytao',
                  name: '键道6',
                  job: downloadJob(c.installProgress?.percent ?? 0),
                  actions: const [],
                  menu: [
                    [MenuEntry('详情', onPress: () {})],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Open the compact touch sheet.
    await tester.tap(find.text('键道6'));
    await tester.pumpAndSettle();
    final progressInSheet = find.descendant(
      of: find.byType(DialogPane),
      matching: find.byType(AppProgress),
    );
    expect(progressInSheet, findsOneWidget);
    expect(
      tester.widget<AppProgress>(progressInSheet).value,
      closeTo(0.15, 0.01),
    );

    // Advance download percentage (same stage -> fires progressListenable only).
    c.receiveInstallProgressForTest(
      const InstallProgressDto(
        stage: 'downloading',
        percent: 75,
        message: '下载中 75%',
      ),
    );
    await tester.pump();

    expect(
      tester.widget<AppProgress>(progressInSheet).value,
      closeTo(0.75, 0.01),
      reason: 'Phone SchemeCard sheet must subscribe to progressListenable',
    );
  });

  // R2-Proof 3 (Q1): refreshSchemas compares only activeSchemaLogoVersion,
  // missing _schemaLogoVersions updates for non-active installed packages.
  test('R2-Proof 3 (Q1): refreshSchemas notifies listeners when a non-active package logo file changes on disk', () async {
    final tmp = Directory.systemTemp.createTempSync('kt-r2-logo-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final logoFile = File('${tmp.path}/xmjd.png')..writeAsBytesSync([1, 2, 3]);

    _useMock(_PackageLogoRefreshCore(logoFile.path));
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    await c.refreshSchemas();
    final versionBefore = c.schemaLogoVersion(logoFile.path);

    var notifies = 0;
    c.addListener(() => notifies++);

    // Rewrite logo file with different size (new version tuple).
    logoFile.writeAsBytesSync([1, 2, 3, 4, 5, 6, 7, 8]);
    await c.refreshSchemas();
    final versionAfter = c.schemaLogoVersion(logoFile.path);

    expect(versionAfter, isNot(equals(versionBefore)));
    expect(
      notifies,
      greaterThan(0),
      reason: 'refreshSchemas updated _schemaLogoVersions for non-active package without notifying',
    );
  });

  // R2-Proof 4 (Q1/Q5): _aiWorkbenchMemory Expando leaks Account A's typed input
  // into Account B when switching accounts while AiPage is unmounted (app hidden).
  testWidgets('R2-Proof 4 (Q1/Q5): AiWorkbenchCard Expando must not leak Account A input to Account B across hide', (
    tester,
  ) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    c.accountUser = const AccountUserDto(
      id: 1,
      name: 'Alice',
      email: 'alice@example.com',
      badges: [],
    );

    tester.view
      ..devicePixelRatio = 1.0
      ..physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pumpAndSettle();

    // Go to AiPage and type Alice's private text.
    c.selectPage(AppPage.ai);
    await tester.pumpAndSettle();
    final field = find.byType(EditableText).last;
    await tester.enterText(field, 'Alice private draft');
    await tester.pump();
    expect(find.text('Alice private draft'), findsOneWidget);

    // Switch to InputPage and hide app so AiPage unmounts and writes _aiWorkbenchMemory.
    c.selectPage(AppPage.input);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    // Switch account to Bob while AiPage is unmounted.
    c.accountUser = const AccountUserDto(
      id: 2,
      name: 'Bob',
      email: 'bob@example.com',
      badges: [],
    );
    c.notifyListeners();

    // Resume app and open AiPage as Bob.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    c.selectPage(AppPage.ai);
    await tester.pumpAndSettle();

    expect(
      find.text('Alice private draft'),
      findsNothing,
      reason: 'Account A draft must never be restored into Account B',
    );
  });

  // R2-Proof 5 (Q2): UserWordsPage uses SliverVariedExtentList whose
  // RenderSliverFixedExtentBoxAdaptor.indexToLayoutOffset sums O(N) extents per frame.
  testWidgets('R2-Proof 5 (Q2): UserWordsPage 20k-row list must not use O(N) SliverVariedExtentList', (
    tester,
  ) async {
    _useMock(_Words20kCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    c.installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '1.0',
        active: true,
        inUse: true,
        hasPackageZip: true,
        supportsUserWords: true,
      ),
    ];

    tester.view
      ..devicePixelRatio = 1.0
      ..physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: UserWordsPage(controller: c, schemeKey: 'keytao'),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byType(SliverVariedExtentList),
      findsNothing,
      reason:
          'SliverVariedExtentList sums 0..index extents linearly on every frame (~20ms p95 on 20k rows); '
          'use a prefix-sum + binary-search RenderSliverFixedExtentBoxAdaptor subclass instead',
    );
  });

  // R2-Proof 6a (Q4): _StaticKeyboardRowsPainter does not listen to ThemeFontInkCache,
  // so it stays stale after async font ink measurement completes.
  testWidgets('R2-Proof 6a (Q4): staticPaint repaints when ThemeFontInkCache finishes measuring a font', (
    tester,
  ) async {
    final skinCore = SkinCore();
    final library = jsonDecode(
      File('test/fixtures/input_library.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final qwerty = (library['keyboards'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((k) => k['id'] == 'keytao.qwerty26');
    final qwertyJson = jsonEncode(qwerty['layout']);
    final look = jsonDecode(jsonEncode(skinCore.find('keytao.blank').looks['light']!))
        as Map<String, dynamic>;
    look['font'] = {
      ...?(look['font'] as Map<String, dynamic>?),
      'effectiveFamily': 'Review2AsyncInkFont',
    };

    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final keyA = GlobalKey();
    final keyB = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            RepaintBoundary(
              key: keyA,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: look,
                  schemeName: '键道6',
                  layoutJsonOverride: qwertyJson,
                  showToolbar: false,
                  fullHeight: true,
                  staticPaint: false,
                ),
              ),
            ),
            RepaintBoundary(
              key: keyB,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: look,
                  schemeName: '键道6',
                  layoutJsonOverride: qwertyJson,
                  showToolbar: false,
                  fullHeight: true,
                  staticPaint: true,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    final inkStyle = tester
        .widget<ThemeInkText>(
          find.descendant(of: find.byKey(keyA), matching: find.byType(ThemeInkText)).first,
        )
        .style;
    ThemeFontInkCache.instance.register(
      inkStyle,
      const ThemeFontInkMetrics(
        refTopEm: -1.4,
        refBottomEm: 0.4,
        inkTopEm: -1.5,
        inkBottomEm: 0.5,
        paraTopEm: -0.9,
        paraBotEm: 0.2,
        measured: true,
      ),
    );
    await tester.pump();

    final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
    expect(
      diff.diffPixels,
      0,
      reason:
          '_StaticKeyboardRowsPainter did not repaint on ThemeFontInkCache notification '
          '(diffPx=${diff.diffPixels}, maxCh=${diff.maxChannelDiff})',
    );
  });

  // R2-Proof 6b (Q4): _StaticKeyboardRowsPainter._paintHint ignores ThemeFontInkCache
  // even when metrics are already pre-registered before initial build.
  testWidgets('R2-Proof 6b (Q4): staticPaint hints match interactive ThemeInkText when font has non-standard ink metrics', (
    tester,
  ) async {
    final skinCore = SkinCore();
    final library = jsonDecode(
      File('test/fixtures/input_library.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final qwerty = (library['keyboards'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((k) => k['id'] == 'keytao.qwerty26');
    final qwertyJson = jsonEncode(qwerty['layout']);
    final look = jsonDecode(jsonEncode(skinCore.find('keytao.blank').looks['light']!))
        as Map<String, dynamic>;
    look['font'] = {
      ...?(look['font'] as Map<String, dynamic>?),
      'effectiveFamily': 'Review2PrewarmedInkFont',
    };

    // Pre-register metrics BEFORE either widget paints so main labels use them,
    // isolating _paintHint's omission of ThemeFontInkCache.
    ThemeFontInkCache.instance.register(
      const TextStyle(
        fontFamily: 'Review2PrewarmedInkFont',
        fontFamilyFallback: ['Noto Color Emoji'],
      ),
      const ThemeFontInkMetrics(
        refTopEm: -1.3,
        refBottomEm: 0.35,
        inkTopEm: -1.4,
        inkBottomEm: 0.45,
        paraTopEm: -0.9,
        paraBotEm: 0.2,
        measured: true,
      ),
    );

    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final keyA = GlobalKey();
    final keyB = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            RepaintBoundary(
              key: keyA,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: look,
                  schemeName: '键道6',
                  layoutJsonOverride: qwertyJson,
                  showToolbar: false,
                  fullHeight: true,
                  staticPaint: false,
                ),
              ),
            ),
            RepaintBoundary(
              key: keyB,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: look,
                  schemeName: '键道6',
                  layoutJsonOverride: qwertyJson,
                  showToolbar: false,
                  fullHeight: true,
                  staticPaint: true,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
    expect(
      diff.diffPixels,
      0,
      reason:
          '_StaticKeyboardRowsPainter._paintHint ignored ThemeFontInkCache '
          '(diffPx=${diff.diffPixels}, maxCh=${diff.maxChannelDiff})',
    );
  });

  // R2-Proof 6c (Q4): _StaticKeyboardRowsPainter ignores MediaQuery.boldText.
  testWidgets('R2-Proof 6c (Q4): staticPaint matches interactive preview when MediaQuery.boldText is true', (
    tester,
  ) async {
    final skinCore = SkinCore();
    final library = jsonDecode(
      File('test/fixtures/input_library.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final qwerty = (library['keyboards'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((k) => k['id'] == 'keytao.qwerty26');
    final qwertyJson = jsonEncode(qwerty['layout']);
    final look = skinCore.find('keytao.blank').looks['light']! as Map<String, dynamic>;

    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final keyA = GlobalKey();
    final keyB = GlobalKey();
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(390, 600), boldText: true),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              RepaintBoundary(
                key: keyA,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: qwertyJson,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: false,
                  ),
                ),
              ),
              RepaintBoundary(
                key: keyB,
                child: SizedBox(
                  width: 390,
                  child: MobileKeyboardPreview(
                    theme: look,
                    schemeName: '键道6',
                    layoutJsonOverride: qwertyJson,
                    showToolbar: false,
                    fullHeight: true,
                    staticPaint: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
    expect(
      diff.diffPixels,
      0,
      reason:
          '_StaticKeyboardRowsPainter ignored MediaQuery.boldText '
          '(diffPx=${diff.diffPixels}, maxCh=${diff.maxChannelDiff})',
    );
  });

  // R2-Proof 6d (Q4): _StaticKeyboardRowsPainter drops mnemonic.group colors when mnemonic has no text.
  testWidgets('R2-Proof 6d (Q4): staticPaint preserves mnemonic.group styling when mnemonic has no text', (
    tester,
  ) async {
    final skinCore = SkinCore();
    final look = skinCore.find('keytao.blank').looks['light']! as Map<String, dynamic>;
    final layoutJson = jsonEncode({
      'id': 'test.mnemonic_group',
      'groups': {
        'highlight': {'background': '#FF0000', 'foreground': '#FFFFFF'},
      },
      'layers': {
        'letters': [
          [
            {
              'label': 'a',
              'value': 'a',
              'mnemonic': {'group': 'highlight'},
            },
            {'label': 'b', 'value': 'b'},
          ],
          [
            {'label': '空格', 'weight': 2.0, 'action': {'type': 'space'}},
          ],
        ],
      },
    });

    await tester.binding.setSurfaceSize(const Size(900, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final keyA = GlobalKey();
    final keyB = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Column(
          children: [
            RepaintBoundary(
              key: keyA,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: look,
                  schemeName: '键道6',
                  layoutJsonOverride: layoutJson,
                  mnemonicHintsOverride: true,
                  showToolbar: false,
                  fullHeight: true,
                  staticPaint: false,
                ),
              ),
            ),
            RepaintBoundary(
              key: keyB,
              child: SizedBox(
                width: 390,
                child: MobileKeyboardPreview(
                  theme: look,
                  schemeName: '键道6',
                  layoutJsonOverride: layoutJson,
                  mnemonicHintsOverride: true,
                  showToolbar: false,
                  fullHeight: true,
                  staticPaint: true,
                ),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final diff = (await tester.runAsync(() => _diffKeys(keyA, keyB)))!;
    expect(
      diff.diffPixels,
      0,
      reason:
          '_StaticKeyboardRowsPainter dropped mnemonic.group fill color '
          '(diffPx=${diff.diffPixels}, maxCh=${diff.maxChannelDiff})',
    );
  });

  // R2-Proof 7a (Q5/Q1): Unmounting hidden pages on hide loses ThemeGrid._all
  // expanded state ("显示全部") on SkinPage.
  testWidgets('R2-Proof 7a (Q5): hide/show preserves expanded ThemeGrid state on SkinPage', (
    tester,
  ) async {
    _useMock(SkinCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    tester.view
      ..devicePixelRatio = 1.0
      ..physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pumpAndSettle();

    c.selectPage(AppPage.skin);
    await tester.pumpAndSettle();
    final showAll = find.byWidgetPredicate(
      (w) => w is AppButton && w.label.startsWith('显示全部'),
    );
    expect(showAll, findsOneWidget);
    tester.widget<AppButton>(showAll).onPress!();
    await tester.pumpAndSettle();
    expect(showAll, findsNothing);

    // Switch to InputPage, hide & resume window, return to SkinPage.
    c.selectPage(AppPage.input);
    await tester.pumpAndSettle();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();

    c.selectPage(AppPage.skin);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('显示全部'),
      findsNothing,
      reason: 'ThemeGrid expanded state was lost when SkinPage unmounted on hide',
    );
  });

  // R2-Proof 7b (Q5): Hiding the window downgrades active visible ThemeThumbnail
  // widgets to flat _summaryOnly() color bars (unmounting MobileKeyboardPreview),
  // leaving a stripped/greyed window surface until unhide rebuild completes.
  testWidgets('R2-Proof 7b (Q5): active SkinPage keeps real ThemeThumbnail previews instead of downgrading to _summaryOnly on hide', (
    tester,
  ) async {
    _useMock(SkinCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    tester.view
      ..devicePixelRatio = 1.0
      ..physicalSize = const Size(1200, 800);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pumpAndSettle();

    c.selectPage(AppPage.skin);
    await tester.pumpAndSettle();
    final thumbKeyboards = find.descendant(
      of: find.byType(ThemeThumbnail),
      matching: find.byType(MobileKeyboardPreview),
    );
    expect(thumbKeyboards, findsWidgets);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));

    expect(
      thumbKeyboards,
      findsWidgets,
      reason:
          'Active visible SkinPage thumbnails downgraded to _summaryOnly() on hide, '
          'stripping keyboards/photos from the window backing store',
    );
  });
}
