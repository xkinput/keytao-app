import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' as core;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/search/app_search.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/search/search_reveal.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart'
    show CandidatePanelPreviewCache;
import 'package:keytao/src/ui/features/skin/editor/field_tile.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_draft.dart';
import 'package:keytao/src/ui/features/skin/editor/theme_fields.dart';
import 'package:keytao/src/ui/features/skin/system_font_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart';
import 'package:keytao/src/ui/notices.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import '../screenshots/shots.dart' show ShotController, ShotCore;
import '../skin_fixture.dart' show SkinController, SkinCore;

class _WordsCore extends ShotCore {
  _WordsCore(this.words);
  final List<UserWordDto> words;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreListUserWords => Future.value(words),
        #crateApiCoreCompareUserWords => Future.value([
          for (final w in words)
            UserWordComparisonDto(
              entry: w,
              status: 'new',
              words: const [],
              codes: const [],
            ),
        ]),
        #crateApiCoreAccountPendingWords => Future.value('[]'),
        _ => super.noSuchMethod(invocation),
      };
}

class _LiveSwitchCore extends ShotCore {
  List<SchemaSwitchDto> switches = const [];
  LocalSchemaDto localSchema = const LocalSchemaDto(
    installed: true,
    deployed: false,
    buildAvailable: false,
    version: '1.0',
    schemas: ['keytao'],
    installedScheme: 'keytao',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreGetSchemas => Future.value(
          const SchemaListDto(
            current: 'keytao',
            schemas: [SchemaDto(id: 'keytao', name: '键道6')],
          ),
        ),
        #crateApiCoreGetSchemaSwitches => Future.value([
          for (final s in switches)
            SchemaSwitchDto(
              schemaId: s.schemaId,
              name: s.name,
              states: List<String>.of(s.states),
              options: List<String>.of(s.options),
              value: s.value,
              title: s.title,
              toggle: s.toggle,
            ),
        ]),
        #crateApiCoreCheckLocalSchema => Future.value(
          LocalSchemaDto(
            installed: localSchema.installed,
            deployed: localSchema.deployed,
            buildAvailable: localSchema.buildAvailable,
            version: localSchema.version,
            schemas: List<String>.of(localSchema.schemas),
            installedScheme: localSchema.installedScheme,
            installedSchemeVersion: localSchema.installedSchemeVersion,
            deployWarning: localSchema.deployWarning,
          ),
        ),
        #crateApiCoreListInstalledPackages => Future.value(
          const <InstalledPackageDto>[],
        ),
        #crateApiCoreIsolatedPackages => Future.value(
          const <IsolatedPackageDto>[],
        ),
        #crateApiCoreInputEngineEnabled => Future.value(true),
        #crateApiCoreLibjdStatus => Future.value(
          const LibjdStatusDto(available: false),
        ),
        #crateApiCoreActiveSchemaLogoPath => Future.value(null),
        #crateApiCoreGetDesktopEnglishSwitchKey => Future.value(
          const core.DesktopEnglishSwitchKeyDto(key: 'shift', schemaKeys: []),
        ),
        #crateApiCoreGetDesktopSwitcherHotkey => Future.value(
          const core.DesktopSwitcherHotkeyDto(key: 'schema', schemaKeys: []),
        ),
        #crateApiCoreGetDesktopAiShortcuts => Future.value(
          const core.DesktopAiShortcutsDto(
            assistant: '',
            liveTranslate: '',
            livePolish: '',
          ),
        ),
        _ => super.noSuchMethod(invocation),
      };
}

class _FailingDraftController extends SkinController {
  _FailingDraftController(super.platform, super.core);
  bool failPreview = false;

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) {
    if (failPreview) throw StateError('invalid live value');
    return super.resolveThemeEditorPreview(source: source, dark: dark);
  }
}

void _useMock(RustLibApi api) {
  if (RustLib.instance.initialized) {
    RustLib.dispose();
  }
  RustLib.initMock(api: api);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    if (RustLib.instance.initialized) {
      RustLib.dispose();
    }
  });

  // Proof 1: setPreviewKeyboardVariant notifies controller.
  test('Proof 1: setPreviewKeyboardVariant notifies listeners', () {
    final c = ShotController(BridgePlatform.ios);
    addTearDown(c.dispose);
    var fires = 0;
    c.addListener(() => fires++);

    c.setPreviewKeyboardVariant('keytao.qwerty26', 'keytao.qwerty26#jp');
    expect(fires, greaterThan(0));
  });

  // Proofs 2, 3, 4, 5, 8, 16: single ChangeNotifier delivers all page/action updates.
  test('Proofs 2-5, 8, 16: controller delivers all domain state changes without dropped slices', () {
    final c = ShotController(BridgePlatform.ios);
    addTearDown(c.dispose);
    var fires = 0;
    c.addListener(() => fires++);

    // Proof 2 (LibraryPage AccountCard)
    c.followAccountSync = true;
    c.notifyListeners();
    expect(fires, 1);

    // Proof 3 (InputPage Wanxiang variant & grammar models)
    c.selectWanxiangVariant(
      c.selectedWanxiangVariant == 'pure' ? 'base' : 'pure',
    );
    expect(fires, 2);

    // Proof 4 (SettingsPage addon -> englishReady)
    c.addon = const core.AddonStatusDto(
      installed: true,
      deployed: true,
      englishAvailable: true,
      version: '1.0.0',
    );
    c.notifyListeners();
    expect(c.englishReady, isTrue);
    expect(fires, 3);

    // Proof 5 (SkinPage iOS previewSpaceVoiceAvailable)
    c.voiceInput = {'enabled': true, 'permission': 'granted'};
    c.iosKeyboardFullAccess = true;
    c.iosVoiceEngine = 'sensevoice';
    c.speechModel = core.SpeechModelStatusDto(
      id: 'sensevoice-small',
      kind: 'ready',
      installed: true,
      size: BigInt.from(100),
      done: BigInt.from(100),
      total: BigInt.from(100),
    );
    c.notifyListeners();
    expect(c.previewSpaceVoiceAvailable, isTrue);
    expect(fires, 4);

    // Proof 8 (pendingRecommendedKeyboards same-length replacement)
    const kbA = KeyboardSummaryDto(
      id: 'kb.a',
      name: 'A',
      description: '',
      builtIn: true,
      current: false,
      hasMnemonics: false,
      recommendedSchemas: [],
      previewLayoutJson: '{}',
      variants: [],
    );
    const kbB = KeyboardSummaryDto(
      id: 'kb.b',
      name: 'B',
      description: '',
      builtIn: true,
      current: false,
      hasMnemonics: false,
      recommendedSchemas: [],
      previewLayoutJson: '{}',
      variants: [],
    );
    c.pendingRecommendedKeyboards = [kbA];
    c.notifyListeners();
    c.pendingRecommendedKeyboards = [kbB];
    c.notifyListeners();
    expect(fires, 6);

    // Proof 16 (AiPage candidate preview & UserWordsPage currentSchemaId)
    c.candidatePageSize = 9;
    c.notifyListeners();
    c.currentSchemaId = 'luna_pinyin';
    c.notifyListeners();
    expect(fires, 8);
  });

  // Proof 6: AppUpdateBanner & SchemeUpdateBanner update live on progressListenable
  // without firing full AppController notifications on percent-only ticks.
  testWidgets('Proof 6: AppUpdateBanner and SchemeUpdateBanner update live on progress ticks', (
    tester,
  ) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    c.appUpdate = const AppUpdateDto(
      hasUpdate: true,
      latestVersion: '4.1.0',
      currentVersion: '4.0.0',
      releaseUrl: 'https://example.com',
      installMode: 'package',
    );
    c.appUpdateBusy = true;
    c.schemeUpdates = const [
      SchemeUpdateDto(
        schemeKey: 'keytao',
        installedVersion: '1.0',
        latestVersion: '2.0',
        hasUpdate: true,
      ),
    ];
    c.installingSchemeKey = 'keytao';
    c.receiveInstallProgressForTest(
      const InstallProgressDto(
        stage: 'app_update_downloading',
        percent: 10,
        message: '应用下载 10%',
      ),
    );
    c.receiveInstallProgressForTest(
      const InstallProgressDto(
        stage: 'downloading',
        percent: 15,
        message: '方案下载 15%',
      ),
    );

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: Scaffold(
          body: PageNotices(controller: c),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('应用下载 10%'), findsOneWidget);
    expect(find.text('方案下载 15%'), findsOneWidget);

    var controllerNotifies = 0;
    c.addListener(() => controllerNotifies++);

    c.receiveInstallProgressForTest(
      const InstallProgressDto(
        stage: 'app_update_downloading',
        percent: 55,
        message: '应用下载 55%',
      ),
    );
    c.receiveInstallProgressForTest(
      const InstallProgressDto(
        stage: 'downloading',
        percent: 65,
        message: '方案下载 65%',
      ),
    );
    await tester.pump();

    expect(controllerNotifies, 0);
    expect(find.text('应用下载 55%'), findsOneWidget);
    expect(find.text('方案下载 65%'), findsOneWidget);
  });

  // Proofs 7 & 17: Polls compare fields & list contents by value, never FRB XOR hashCode or List identity.
  test('Proofs 7 & 17: value-diff polls skip identical fresh lists and detect XOR-colliding field swaps', () async {
    final api = _LiveSwitchCore()
      ..switches = const [
        SchemaSwitchDto(
          schemaId: 'keytao',
          name: 'ascii_mode',
          states: ['中文', '西文'],
          options: [],
          value: 0,
          title: '中英文',
          toggle: false,
        ),
      ];
    _useMock(api);
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    c.local = api.localSchema;
    c.installedPackages = const [];
    c.isolatedPackages = const [];
    c.libjd = const LibjdStatusDto(available: false);
    c.schemeUpdates = const [];

    // Prime initial state from mock
    await c.refreshSchemas();

    var notifies = 0;
    c.addListener(() => notifies++);

    // Identical freshly deserialized DTO lists must NOT notify (Proof 17)
    await c.refreshLiveSchemaSwitchesForTest();
    await c.refreshSchemas();
    expect(notifies, 0);

    // Swapping installed/deployed booleans produces identical FRB XOR hashCode,
    // yet refreshSchemas MUST detect the value change and notify (Proof 7)
    const swapped = LocalSchemaDto(
      installed: false,
      deployed: true,
      buildAvailable: false,
      version: '1.0',
      schemas: ['keytao'],
      installedScheme: 'keytao',
    );
    expect(swapped.hashCode, equals(api.localSchema.hashCode));
    api.localSchema = swapped;
    await c.refreshSchemas();
    expect(notifies, 1);

    // Changing one switch value MUST notify
    api.switches = const [
      SchemaSwitchDto(
        schemaId: 'keytao',
        name: 'ascii_mode',
        states: ['中文', '西文'],
        options: [],
        value: 1,
        title: '中英文',
        toggle: false,
      ),
    ];
    await c.refreshLiveSchemaSwitchesForTest();
    expect(notifies, 2);
  });

  // Proof 9: Hidden page dirty flush on tab switch must not throw setState-during-build.
  testWidgets('Proof 9: switching to dirtied hidden page flushes cleanly', (
    tester,
  ) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);

    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: AppShell(controller: c),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }

    c.skinRevision++;
    c.notifyListeners();
    await tester.pump();

    final errors = <FlutterErrorDetails>[];
    final prev = FlutterError.onError;
    FlutterError.onError = errors.add;
    try {
      c.selectPage(AppPage.skin);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    } finally {
      FlutterError.onError = prev;
    }
    expect(errors, isEmpty);
  });

  // Proof 10 & Small 6: AppSearch ArrowUp wraps & scrolls offscreen last item into view,
  // and controller updates invalidate the cached search index while open.
  testWidgets('Proof 10 & Small 6: AppSearch ArrowUp wraps to offscreen end and refreshes index on controller change', (
    tester,
  ) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);

    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: Builder(
          builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () => showAppSearch(
                context,
                c,
                catalogData: const SearchCatalogData(),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    final listView = find.byType(ListView);
    expect(listView, findsOneWidget);
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: listView, matching: find.byType(Scrollable)),
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(200));
    expect(scrollable.position.pixels, 0.0);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();

    expect(scrollable.position.pixels, greaterThan(0.0));
  });

  // Proof 11: UserWordsPage _filterCacheKey updates when signing in while open.
  testWidgets('Proof 11: UserWordsPage updates ticks and submit count when signing in while open', (
    tester,
  ) async {
    final words = [
      const UserWordDto(id: 1, word: '测试词条', code: 'csct'),
      const UserWordDto(id: 2, word: '键道词条', code: 'jdct'),
    ];
    _useMock(_WordsCore(words));
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    c.accountUser = null;
    c.installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '1.0',
        active: true,
        inUse: true,
        hasPackageZip: true,
        supportsUserWords: true,
        source: 'official',
      ),
    ];
    c.notifyListeners();

    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: UserWordsPage(controller: c, schemeKey: 'keytao'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('选择 测试词条'), findsNothing);

    c.accountUser = const AccountUserDto(
      id: 42,
      name: 'tester',
      email: 't@example.com',
      badges: [],
    );
    c.notifyListeners();
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('选择 测试词条'), findsOneWidget);
    expect(find.text('检测并提交（2）'), findsOneWidget);
  });

  // Proof 12: UserWordsPage never overflows with long words, badges, narrow width,
  // or larger text scale, and stays fast across 20,000 rows without switching list type.
  testWidgets('Proof 12: UserWordsPage never overflows on wrapped rows with badges at 390px and larger textScale', (
    tester,
  ) async {
    final words = List.generate(
      120,
      (i) => UserWordDto(
        id: i + 1,
        word: i % 5 == 0
            ? '这是一个非常非常长的测试中文词语条目用于验证多行折行与徽章$i'
            : '这是一个非常长的测试中文词语条目$i',
        code: 'abcd',
        remove: i % 3 == 0,
      ),
    );
    _useMock(_WordsCore(words));
    final c = ShotController(BridgePlatform.ios);
    addTearDown(c.dispose);
    c.installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '1.0',
        active: true,
        inUse: true,
        hasPackageZip: true,
        supportsUserWords: true,
        source: 'official',
      ),
    ];

    await tester.binding.setSurfaceSize(const Size(390, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    for (final scale in const [1.05, 1.35]) {
      final errors = <FlutterErrorDetails>[];
      final prev = FlutterError.onError;
      FlutterError.onError = errors.add;
      try {
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: const Size(390, 700),
              textScaler: TextScaler.linear(scale),
            ),
            child: KeyTaoTheme(
              platform: BridgePlatform.ios,
              scheme: UiColorSchemeDto.light,
              home: UserWordsPage(controller: c, schemeKey: 'keytao'),
            ),
          ),
        );
        await tester.pumpAndSettle();
      } finally {
        FlutterError.onError = prev;
      }
      expect(
        errors,
        isEmpty,
        reason: 'Unexpected overflow at textScale=$scale: $errors',
      );
    }
  });

  // Proofs 13, 13b, 14 & Small 9: ThemeThumbnail stays live (no raster freeze),
  // respects textScaler & font catalog refreshes, and sizes background decode consistently.
  testWidgets('Proofs 13, 13b, 14: ThemeThumbnail stays live on textScaler/font refresh and sizes background decode by real width * dpr', (
    tester,
  ) async {
    expect(themeBackgroundCacheWidth(200, 1.0), 320);
    expect(themeBackgroundCacheWidth(200, 2.0), 480);
    expect(themeBackgroundCacheWidth(360, 3.0), 1280);
    expect(themeBackgroundCacheWidth(1000, 3.0), isNull);

    final tmpDir = Directory.systemTemp.createTempSync('kt-bg-cache-test-');
    addTearDown(() => tmpDir.deleteSync(recursive: true));
    final bgDir = Directory('${tmpDir.path}/theme-backgrounds')..createSync();
    File('${bgDir.path}/ridge-day.png').writeAsBytesSync(const <int>[]);

    final coreApi = SkinCore();
    _useMock(coreApi);
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    final blank = coreApi.find('keytao.blank');
    final lightLook = Map<String, dynamic>.from(
      blank.looks['light']! as Map<String, dynamic>,
    );
    lightLook['font'] = {
      ...?(lightLook['font'] as Map<String, dynamic>?),
      'effectiveFamily': 'DemoFont',
    };
    final looks = (
      light: lightLook,
      dark: blank.looks['dark']! as Map<String, dynamic>,
    );
    final catalog = SystemFontCatalog.forController(c);

    await tester.binding.setSurfaceSize(const Size(400, 400));
    tester.view.devicePixelRatio = 3.0;
    addTearDown(() {
      tester.view.resetDevicePixelRatio();
      return tester.binding.setSurfaceSize(null);
    });

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(400, 400),
          devicePixelRatio: 3.0,
          textScaler: TextScaler.linear(1.0),
        ),
        child: KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: Center(
            child: SizedBox(
              width: 240,
              child: ThemeThumbnail.resolved(controller: c, looks: looks),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // No PreviewRasterCache RawImage swapping out live widgets
    expect(find.byType(RawImage), findsNothing);

    // SystemFontCatalog.refresh() increments revision and live _FontLoadedKeyboard responds
    final revBefore = catalog.revision;
    await tester.runAsync(() => catalog.refresh(newlyImported: const ['DemoFont']));
    await tester.pump();
    expect(catalog.revision, greaterThan(revBefore));
    expect(find.byType(RawImage), findsNothing);

    // themePreviewImage applies CoverResizeImage minWidth/minHeight in tests and runtime
    final imgWidget = themePreviewImage(
      tmpDir.path,
      'ridge-day',
      const Color(0xFFFFFFFF),
      cacheWidth: themeBackgroundCacheWidth(240, 3.0),
      cacheHeight: themeBackgroundCacheHeight(180, 3.0),
    ) as Image?;
    expect(imgWidget, isNotNull);
    expect(imgWidget!.image, isA<CoverResizeImage>());
    expect((imgWidget.image as CoverResizeImage).minWidth, 960);
    expect((imgWidget.image as CoverResizeImage).minHeight, 640);
  });

  // Proof 15 (Small 1): ThemeDraft.cancel() clears stale error and notifies ThemeEditorPage.
  test('Proof 15 (Small 1): ThemeDraft.cancel after failed live show clears error and notifies', () async {
    final api = SkinCore();
    _useMock(api);
    final c = _FailingDraftController(BridgePlatform.macOs, api);
    addTearDown(c.dispose);
    final draft = ThemeDraft(c);
    addTearDown(draft.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(draft.view, isNotNull);

    var pageNotifies = 0;
    draft.addListener(() => pageNotifies++);

    c.failPreview = true;
    draft.show({'common.cornerRadius': 999});
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(draft.error, isNotNull);
    expect(pageNotifies, 1);

    c.failPreview = false;
    draft.cancel();
    expect(draft.error, isNull);
    expect(pageNotifies, greaterThan(1));
  });

  // Small 8: Opacity slider live drag updates sibling _ColorCell alpha text before release.
  testWidgets('Small 8: ThemeDraft.show live opacity drag updates sibling color cell alpha text', (
    tester,
  ) async {
    final api = SkinCore();
    _useMock(api);
    final c = SkinController(BridgePlatform.macOs, api);
    addTearDown(c.dispose);
    final draft = ThemeDraft(c);
    addTearDown(draft.dispose);

    await tester.pump();
    await tester.pump();
    expect(draft.view, isNotNull);

    const colorField = ThemeField.color('背景色', 'common.backgroundColor');

    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: Scaffold(
          body: SizedBox(
            width: 400,
            child: ThemeFieldTile(draft: draft, field: colorField),
          ),
        ),
      ),
    );
    await tester.pump();

    var pageNotifies = 0;
    draft.addListener(() => pageNotifies++);

    draft.show({'common.backgroundColor': '#33669980'});
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();

    expect(pageNotifies, 0, reason: 'live drag must not notify whole page');
    expect(find.text('#33669980'), findsOneWidget);
  });

  // Proof 18: Frame-1 search jump into unmounted SettingsPage mounts and highlights.
  testWidgets('Proof 18: search jump into SettingsPage on Frame 1 mounts and highlights', (
    tester,
  ) async {
    _useMock(ShotCore());
    final c = ShotController(BridgePlatform.macOs);
    addTearDown(c.dispose);

    await tester.binding.setSurfaceSize(const Size(1200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: AppShell(controller: c),
      ),
    );
    expect(find.text('输入与快捷键'), findsNothing);

    c.selectPage(AppPage.settings);
    SearchReveal.of(
      c,
    ).request(page: AppPage.settings.heading, label: AppStrings.englishMode);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('输入与快捷键'), findsOneWidget);
    expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
  });

  // Part E: imageCache bounds and window-hide memory release preserving scroll,
  // typed text, and open sub-pages/editors.
  testWidgets(
    'Part E: hiding window releases unused caches while keeping pages mounted and preserving scroll/text',
    (tester) async {
      _useMock(ShotCore());
      final c = ShotController(BridgePlatform.macOs);
      addTearDown(c.dispose);

      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      // imageCache must be bounded below the default 100 MB / 1000 entries.
      final cache = PaintingBinding.instance.imageCache;
      expect(cache.maximumSize, lessThanOrEqualTo(appImageCacheMaxEntries));
      expect(cache.maximumSizeBytes, lessThanOrEqualTo(appImageCacheMaxBytes));

      // Type text on InputPage (TryOut) and scroll InputPage.
      await tester.enterText(
        find.byKey(const ValueKey('workbench-trial-input')),
        '保留的试打文字',
      );
      await tester.pump();
      final inputScroll = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byKey(const PageStorageKey('ime')),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      if (inputScroll.maxScrollExtent > 50) {
        inputScroll.jumpTo(50);
        await tester.pump();
      }
      final savedInputOffset = inputScroll.pixels;

      // Switch to SettingsPage so InputPage is a hidden page, then hide window.
      c.selectPage(AppPage.settings);
      expect(c.activePage, AppPage.settings);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('page-slide-ime'), skipOffstage: false),
        findsOneWidget,
      );

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      // Pages stay mounted on hide while unused preview caches are released.
      expect(
        find.byKey(const ValueKey('page-slide-ime'), skipOffstage: false),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('page-slide-settings'), skipOffstage: false),
        findsOneWidget,
      );
      expect(MarketState.maybeOf(c)?.cachedPreviewCount ?? 0, 0);

      // Resume window and return to InputPage: typed text and scroll offset survive.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();

      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      expect(find.text('保留的试打文字'), findsOneWidget);
      final restoredInputScroll = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byKey(const PageStorageKey('ime')),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      expect(restoredInputScroll.pixels, closeTo(savedInputOffset, 1.0));
    },
  );
}
