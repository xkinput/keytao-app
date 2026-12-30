import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/bootstrap.dart' show deleteLegacyStartupSnapshot;
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;

class _StagedAndroidHost extends AndroidHost {
  _StagedAndroidHost({
    Map<String, dynamic>? storage,
    Map<String, dynamic>? ime,
  }) : storage = storage ?? {'granted': true, 'writable': true, 'path': '/tmp'},
       ime = ime ?? {'enabled': true, 'selected': true};

  Map<String, dynamic> storage;
  Map<String, dynamic> ime;

  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async =>
      Map<String, dynamic>.from(storage);

  @override
  Future<Map<String, dynamic>> imeStatus() async =>
      Map<String, dynamic>.from(ime);

  @override
  Future<Map<String, dynamic>> voiceInputStatus() async => {
    'enabled': false,
    'recognitionAvailable': false,
  };

  @override
  Future<bool> syncSystemPalette() async => false;

  @override
  Stream<InstallProgressDto> get installProgress => const Stream.empty();
}

class _StagedCore extends FakeCore {
  final List<String> order = [];
  bool migrationPending = false;
  bool throwOnMigrate = false;
  int migrateToIsolatedCalls = 0;
  int getSchemasCalls = 0;
  int getComponentVersionsCalls = 0;
  Completer<void>? stage2ThemeGate;
  Completer<void>? stage2KeySoundsGate;

  LocalSchemaDto localValue = _xyLocal;
  String? currentSchemaValue = 'xkjd_xy';
  List<SchemaDto> schemasValue = _xySchemas;
  List<IsolatedPackageDto> isolatedValue = _xyIsolated;
  List<InstalledPackageDto> installedValue = _xyInstalled;
  ImeUiSettingsDto uiSettingsValue = _uiSettings;
  List<KeyboardSummaryDto> keyboardsValue = _ownKeyboardActive;
  List<ThemeSummaryDto> themesValue = _myThemeActive;
  List<SchemaSwitchDto> switchesValue = const [
    SchemaSwitchDto(
      schemaId: 'xkjd_xy',
      name: 'ascii_mode',
      title: '中/英',
      states: ['中文', '英文'],
      options: ['ascii_mode'],
      value: 0,
      toggle: true,
    ),
  ];
  MobileKeySoundSettingsDto keySoundsValue = const MobileKeySoundSettingsDto(
    enabled: false,
    volume: 100,
    profile: 'default',
    library_: [],
    soundsDir: '',
    message: '',
  );
  String toolbarButtonsJson = '[{"id":"emoji","visible":true}]';
  EnglishModeDto desktopEnglishValue = EnglishModeDto.schema;

  @override
  Future<OnboardingDto> crateApiCoreOnboarding() async =>
      const OnboardingDto(completed: true);

  @override
  Future<bool> crateApiCorePackageMigrationPending() async => migrationPending;

  @override
  Future<String?> crateApiCoreMigrateToIsolated({
    required FutureOr<String> Function() androidDeploy,
  }) async {
    order.add('migrateToIsolated');
    migrateToIsolatedCalls++;
    if (throwOnMigrate) {
      throw StateError('方案目录迁移失败：磁盘只读');
    }
    return null;
  }

  @override
  Future<String?> crateApiCorePendingMigrationBackupDir() async => null;

  @override
  Future<LocalSchemaDto> crateApiCoreCheckLocalSchema() async {
    order.add('checkLocalSchema');
    return localValue;
  }

  @override
  Future<SchemaListDto> crateApiCoreGetSchemas() async {
    getSchemasCalls++;
    return SchemaListDto(current: currentSchemaValue, schemas: schemasValue);
  }

  @override
  Future<List<SchemaSwitchDto>> crateApiCoreGetSchemaSwitches() async =>
      switchesValue;

  @override
  Future<List<IsolatedPackageDto>> crateApiCoreIsolatedPackages() async =>
      isolatedValue;

  @override
  Future<List<InstalledPackageDto>> crateApiCoreListInstalledPackages() async =>
      installedValue;

  @override
  Future<ImeUiSettingsDto> crateApiCoreGetImeUiSettings() async =>
      uiSettingsValue;

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      keyboardsValue;

  @override
  Future<List<ThemeSummaryDto>> crateApiCoreGetThemeLibrary() async {
    if (stage2ThemeGate != null && !stage2ThemeGate!.isCompleted) {
      await stage2ThemeGate!.future;
    }
    return themesValue;
  }

  @override
  Future<MobileKeySoundSettingsDto>
  crateApiCoreGetMobileKeySoundSettings() async {
    if (stage2KeySoundsGate != null && !stage2KeySoundsGate!.isCompleted) {
      await stage2KeySoundsGate!.future;
    }
    return keySoundsValue;
  }

  @override
  Future<MobileKeySoundSettingsDto> crateApiCoreSetMobileKeySoundSettings({
    required bool enabled,
    required int volume,
    required String profile,
  }) async => MobileKeySoundSettingsDto(
    enabled: enabled,
    volume: volume,
    profile: profile,
    library_: const [],
    soundsDir: '',
    message: '',
  );

  @override
  Future<String> crateApiCoreGetMobileToolbarButtons() async =>
      toolbarButtonsJson;

  @override
  Future<String> crateApiCoreSetMobileToolbarButtons({
    required String buttonsJson,
  }) async => buttonsJson;

  @override
  Future<EnglishModeDto> crateApiCoreGetDesktopEnglishMode() async =>
      desktopEnglishValue;

  @override
  Future<EnglishModeDto> crateApiCoreSetDesktopEnglishMode({
    required EnglishModeDto mode,
  }) async => mode;

  @override
  Future<ComponentVersionsDto> crateApiCoreGetComponentVersions() async {
    getComponentVersionsCalls++;
    return super.crateApiCoreGetComponentVersions();
  }
}

const _xyLocal = LocalSchemaDto(
  installed: true,
  deployed: true,
  buildAvailable: true,
  version: 'v1.0',
  schemas: ['xkjd_xy'],
  installedScheme: 'local-xkjd-xy',
  installedSchemeVersion: 'v1.0',
);

const _xySchemas = [SchemaDto(id: 'xkjd_xy', name: '星空两笔XY')];

const _xyIsolated = [
  IsolatedPackageDto(
    packageKey: 'local-xkjd-xy',
    displayName: '星空两笔XY',
    active: true,
    ready: true,
    schemas: _xySchemas,
  ),
];

const _xyInstalled = [
  InstalledPackageDto(
    schemeKey: 'local-xkjd-xy',
    version: 'v1.0',
    active: true,
    inUse: true,
    hasPackageZip: true,
    source: 'local',
    displayName: '星空两笔XY',
  ),
];

const _uiSettings = ImeUiSettingsDto(
  colorScheme: UiColorSchemeDto.light,
  effectiveColorScheme: EffectiveColorSchemeDto.light,
  orientation: PanelOrientationDto.horizontal,
  embeddedComposition: false,
  hideCandidatePanel: false,
  showTrayModeIndicator: false,
  effectiveEmbeddedComposition: false,
  accentColor: '#2563eb',
  fontSize: 18,
  cornerRadius: 12,
  backgroundColor: '',
  themeExists: true,
  message: '',
);

const _ownKeyboardActive = [
  KeyboardSummaryDto(
    id: 'my.own_kb',
    name: '我的键盘',
    builtIn: false,
    current: true,
    hasMnemonics: false,
    recommendedSchemas: [],
    previewLayoutJson: '{}',
  ),
  KeyboardSummaryDto(
    id: 'keytao.qwerty26',
    name: '标准26键',
    builtIn: true,
    current: false,
    hasMnemonics: false,
    recommendedSchemas: [],
    previewLayoutJson: '{}',
  ),
];

const _standardKeyboardActive = [
  KeyboardSummaryDto(
    id: 'my.own_kb',
    name: '我的键盘',
    builtIn: false,
    current: false,
    hasMnemonics: false,
    recommendedSchemas: [],
    previewLayoutJson: '{}',
  ),
  KeyboardSummaryDto(
    id: 'keytao.qwerty26',
    name: '标准26键',
    builtIn: true,
    current: true,
    hasMnemonics: false,
    recommendedSchemas: [],
    previewLayoutJson: '{}',
  ),
];

const _previewColors = ThemePreviewColorsDto(
  background: '#ffffff',
  foreground: '#000000',
  accent: '#2563eb',
);

const _myThemeActive = [
  ThemeSummaryDto(
    id: 'my.theme',
    name: '我的主题',
    builtIn: false,
    category: 'custom',
    current: true,
    light: _previewColors,
    dark: _previewColors,
  ),
  ThemeSummaryDto(
    id: 'keytao.blank',
    name: '留白',
    builtIn: true,
    category: 'solid',
    current: false,
    light: _previewColors,
    dark: _previewColors,
  ),
];

const _blankThemeActive = [
  ThemeSummaryDto(
    id: 'my.theme',
    name: '我的主题',
    builtIn: false,
    category: 'custom',
    current: false,
    light: _previewColors,
    dark: _previewColors,
  ),
  ThemeSummaryDto(
    id: 'keytao.blank',
    name: '留白',
    builtIn: true,
    category: 'solid',
    current: true,
    light: _previewColors,
    dark: _previewColors,
  ),
];

Directory _makeInitializedWorkspaceSync() {
  final dir = Directory.systemTemp.createTempSync('keytao-staged-');
  File('${dir.path}/runtime/.keytao-migration.json')
    ..createSync(recursive: true)
    ..writeAsStringSync('{"version":1}');
  File('${dir.path}/installation.yaml').writeAsStringSync('installation_id: test\n');
  return dir;
}

Future<Directory> _makeInitializedWorkspace() async =>
    _makeInitializedWorkspaceSync();

void main() {
  test('deleteLegacyStartupSnapshot removes leftover snapshot and tmp files', () async {
    final dir = await Directory.systemTemp.createTemp('keytao-legacy-snap-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final snap = File('${dir.path}/startup-snapshot.json');
    final tmp = File('${dir.path}/startup-snapshot.json.tmp');
    await snap.writeAsString('{"version":1}');
    await tmp.writeAsString('partial');

    await deleteLegacyStartupSnapshot(dir.path);

    expect(await snap.exists(), isFalse);
    expect(await tmp.exists(), isFalse);
    // Calling again when absent succeeds cleanly.
    await deleteLegacyStartupSnapshot(dir.path);
  });

  testWidgets(
    'first page shows fixed-height frame without jumping 检测中 text while Stage 1 loads',
    (tester) async {
      final api = _StagedCore();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final dir = _makeInitializedWorkspaceSync();
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });

      final bridgeGate = Completer<BridgeInfo>();
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0',
          userRoot: '',
        ),
        initializeBridge: () => bridgeGate.future,
        android: _StagedAndroidHost(),
      );
      addTearDown(c.dispose);

      await tester.pumpWidget(KeyTaoApp(controller: c));
      final startup = c.retryStartup();
      await tester.pump();

      final currentCard = find.byKey(const ValueKey('workbench-current-card'));
      expect(currentCard, findsOneWidget);
      expect(
        find.descendant(of: currentCard, matching: find.text('检测中')),
        findsNothing,
      );
      expect(find.text('正在读取本机配置'), findsNothing);
      expect(find.text('正在读取输入方案'), findsNothing);
      final heightWhileLoading = tester.getSize(currentCard).height;

      bridgeGate.complete(
        BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0',
          userRoot: dir.path,
        ),
      );
      await startup;
      await tester.pump();

      expect(find.text('星空两笔XY'), findsWidgets);
      final heightAfterLoad = tester.getSize(currentCard).height;
      // Same fixed height frame before and after real Stage 1 data arrives.
      expect((heightAfterLoad - heightWhileLoading).abs(), lessThanOrEqualTo(4));

      c.onPause();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  test(
    'fresh install runs migrateToIsolated before first read; initialized install defers it to Stage 2 and surfaces errors',
    () async {
      // 1. Fresh install (no migration marker / installation.yaml).
      final freshDir = await Directory.systemTemp.createTemp('keytao-fresh-');
      addTearDown(() async {
        if (await freshDir.exists()) await freshDir.delete(recursive: true);
      });
      final freshApi = _StagedCore();
      RustLib.initMock(api: freshApi);
      final freshCtrl = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '4.0.0',
          userRoot: freshDir.path,
        ),
      );
      await freshCtrl.retryStartup();
      await freshCtrl.waitForDeferredStartupForTest();
      expect(
        freshApi.order.indexOf('migrateToIsolated'),
        lessThan(freshApi.order.indexOf('checkLocalSchema')),
      );
      freshCtrl.dispose();
      RustLib.dispose();

      // 2. Initialized workspace defers routine migrateToIsolated to Stage 2 and reports errors.
      final initDir = await _makeInitializedWorkspace();
      addTearDown(() async {
        if (await initDir.exists()) await initDir.delete(recursive: true);
      });
      final initApi = _StagedCore()..throwOnMigrate = true;
      RustLib.initMock(api: initApi);
      addTearDown(RustLib.dispose);
      final initCtrl = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '4.0.0',
          userRoot: initDir.path,
        ),
      );
      addTearDown(initCtrl.dispose);

      await initCtrl.retryStartup();
      // Stage 1 read local before Stage 2 ran deferred migration.
      expect(initApi.order, ['checkLocalSchema']);
      await initCtrl.waitForDeferredStartupForTest();
      expect(initApi.order, ['checkLocalSchema', 'migrateToIsolated']);
      expect(initCtrl.migrationError, contains('方案目录迁移失败'));
    },
  );

  test(
    'Stage 2 never overwrites user edits made while Stage 2 is running, and stops on onPause',
    () async {
      final dir = _makeInitializedWorkspaceSync();
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final themeGate = Completer<void>();
      final soundGate = Completer<void>();
      final api = _StagedCore()
        ..stage2ThemeGate = themeGate
        ..stage2KeySoundsGate = soundGate;
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0',
          userRoot: dir.path,
        ),
        android: _StagedAndroidHost(),
      );
      addTearDown(c.dispose);

      await c.retryStartup();
      // Allow Stage 2 to enter getMobileKeySoundSettings (blocked on soundGate).
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // User changes key sounds and theme while Stage 2 is still in flight.
      await c.saveMobileKeySounds(enabled: true, volume: 75, profile: 'click');
      await c.themeLibraryAction(
        () async => 'keytao.blank',
        appliedThemeId: 'keytao.blank',
      );
      expect(c.mobileKeySounds?.profile, 'click');
      expect(c.activeThemeId, 'keytao.blank');

      // Release Stage 2 gates with old data from before user edits.
      soundGate.complete();
      themeGate.complete();
      await c.waitForDeferredStartupForTest();

      // User's edits must NEVER be overwritten by Stage 2.
      expect(c.mobileKeySounds?.profile, 'click');
      expect(c.mobileKeySounds?.enabled, isTrue);
      expect(c.activeThemeId, 'keytao.blank');

      // Pause test: onPause stops a fresh Stage 2 before component versions run.
      final api2 = _StagedCore();
      RustLib.dispose();
      RustLib.initMock(api: api2);
      final c2 = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0',
          userRoot: dir.path,
        ),
        android: _StagedAndroidHost(),
      );
      addTearDown(c2.dispose);
      await c2.retryStartup();
      c2.onPause();
      await c2.waitForDeferredStartupForTest();
      expect(api2.getComponentVersionsCalls, 0);
    },
  );

  test(
    'resume reads full state quietly and Android late storage permission runs migration and Stage 2 once',
    () async {
      final dir = await Directory.systemTemp.createTemp('keytao-resume-');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final android = _StagedAndroidHost(
        storage: {'granted': false, 'writable': false},
        ime: {'enabled': true, 'selected': true},
      );
      final api = _StagedCore();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0',
          userRoot: dir.path,
        ),
        android: android,
      );
      addTearDown(c.dispose);

      await c.retryStartup();
      await c.waitForDeferredStartupForTest();
      expect(c.storageReady, isFalse);
      expect(api.migrateToIsolatedCalls, 0);
      expect(c.keyboards, isEmpty);
      expect(c.activeThemeId, isNull);

      // Grant storage permission and return to app.
      android.storage = {'granted': true, 'writable': true, 'path': dir.path};
      c.onResume();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(c.storageReady, isTrue);
      expect(api.migrateToIsolatedCalls, 1);
      expect(c.keyboards.singleWhere((k) => k.current).id, 'my.own_kb');
      expect(c.activeThemeId, 'my.theme');
      expect(c.schemaSwitches.single.value, 0);

      // External edits while away + IME unselected.
      var notifications = 0;
      c.addListener(() => notifications++);
      android.ime = {'enabled': true, 'selected': false};
      api
        ..currentSchemaValue = 'xkjd_alt'
        ..keyboardsValue = _standardKeyboardActive
        ..themesValue = _blankThemeActive
        ..switchesValue = const [
          SchemaSwitchDto(
            schemaId: 'xkjd_xy',
            name: 'ascii_mode',
            title: '中/英',
            states: ['中文', '英文'],
            options: ['ascii_mode'],
            value: 1,
            toggle: true,
          ),
        ];

      c.onResume();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      // Migration ran only once; all resumed state is fresh and UI was notified.
      expect(api.migrateToIsolatedCalls, 1);
      expect(c.busy, isFalse);
      expect(c.currentSchemaId, 'xkjd_alt');
      expect(c.keyboards.singleWhere((k) => k.current).id, 'keytao.qwerty26');
      expect(c.activeThemeId, 'keytao.blank');
      expect(c.schemaSwitches.single.value, 1);
      expect(c.ime?['selected'], isFalse);
      expect(notifications, greaterThan(0));
    },
  );
}
