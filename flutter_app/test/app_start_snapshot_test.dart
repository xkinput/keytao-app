import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/components/status.dart' show LoadingPulse;
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';

import 'controller_parity_test.dart' show FakeCore;

class _FakeAndroidHost extends AndroidHost {
  _FakeAndroidHost();

  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async => {
    'granted': true,
    'writable': true,
    'path': '/tmp/fake',
  };

  @override
  Future<Map<String, dynamic>> imeStatus() async => {
    'enabled': true,
    'selected': true,
  };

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

class _StartupCore extends FakeCore {
  _StartupCore({
    required LocalSchemaDto initialLocal,
    required List<SchemaDto> initialSchemas,
    required String? initialCurrentSchemaId,
    required List<IsolatedPackageDto> initialIsolated,
    required List<InstalledPackageDto> initialInstalled,
  }) : _local = initialLocal,
       _schemas = initialSchemas,
       _currentSchemaId = initialCurrentSchemaId,
       _isolated = initialIsolated,
       _installed = initialInstalled;

  final LocalSchemaDto _local;
  final List<SchemaDto> _schemas;
  final String? _currentSchemaId;
  final List<IsolatedPackageDto> _isolated;
  final List<InstalledPackageDto> _installed;
  int syncPreviewCalls = 0;
  int deployCalls = 0;
  int removeCalls = 0;
  int syncCalls = 0;
  int checkLocalCalls = 0;
  int componentVersionsCalls = 0;

  @override
  Future<OnboardingDto> crateApiCoreOnboarding() async =>
      const OnboardingDto(completed: true);

  @override
  Future<bool> crateApiCorePackageMigrationPending() async => false;

  @override
  Future<String?> crateApiCoreMigrateToIsolated({
    required FutureOr<String> Function() androidDeploy,
  }) async => null;

  @override
  Future<LocalSchemaDto> crateApiCoreCheckLocalSchema() async {
    checkLocalCalls++;
    return _local;
  }

  @override
  Future<SchemaListDto> crateApiCoreGetSchemas() async =>
      SchemaListDto(current: _currentSchemaId, schemas: _schemas);

  @override
  Future<List<IsolatedPackageDto>> crateApiCoreIsolatedPackages() async =>
      _isolated;

  @override
  Future<List<InstalledPackageDto>> crateApiCoreListInstalledPackages() async =>
      _installed;

  @override
  Future<AndroidImeInputSettingsDto>
  crateApiCoreGetAndroidImeInputSettings() async => _androidSettings;

  @override
  Future<LibjdStatusDto> crateApiCoreLibjdStatus() async =>
      const LibjdStatusDto(available: true, installedVersion: '1.0');

  @override
  Future<ComponentVersionsDto> crateApiCoreGetComponentVersions() async {
    componentVersionsCalls++;
    return super.crateApiCoreGetComponentVersions();
  }

  @override
  Future<DeployResultDto> crateApiCoreDeployDefault() async {
    deployCalls++;
    return const DeployResultDto(success: true, message: 'ok');
  }

  @override
  Future<List<String>> crateApiCoreRemoveSchemePackage({
    required String schemeKey,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    removeCalls++;
    return const [];
  }

  @override
  Future<void> crateApiCoreSyncRimeUserData() async {
    syncCalls++;
  }

  @override
  String crateApiCoreResolveCandidatePanelPreview({
    required UiColorSchemeDto colorScheme,
    required String accentColor,
    required double fontSize,
    required bool systemDark,
    double? cornerRadius,
    required String backgroundColor,
  }) {
    syncPreviewCalls++;
    return super.crateApiCoreResolveCandidatePanelPreview(
      colorScheme: colorScheme,
      accentColor: accentColor,
      fontSize: fontSize,
      systemDark: systemDark,
      cornerRadius: cornerRadius,
      backgroundColor: backgroundColor,
    );
  }
}

Map<String, dynamic> _samplePreviewTheme(FakeCore core) =>
    jsonDecode(
      core.crateApiCoreResolveCandidatePanelPreview(
        colorScheme: UiColorSchemeDto.light,
        accentColor: '#2563eb',
        fontSize: 18,
        systemDark: false,
        cornerRadius: 12,
        backgroundColor: '',
      ),
    ) as Map<String, dynamic>;

const _xyLocal = LocalSchemaDto(
  installed: true,
  deployed: true,
  buildAvailable: true,
  version: '21133a635c49',
  schemas: ['xkjd_xy'],
  installedScheme: 'local-xkjd-xy',
  installedSchemeVersion: '21133a635c49',
);

const _xySchemas = [SchemaDto(id: 'xkjd_xy', name: '星空两笔XY 【1.18】')];

const _xyIsolated = [
  IsolatedPackageDto(
    packageKey: 'local-xkjd-xy',
    displayName: '星空两笔XY 【1.18】',
    active: true,
    ready: true,
    schemas: _xySchemas,
  ),
];

const _xyInstalled = [
  InstalledPackageDto(
    schemeKey: 'local-xkjd-xy',
    version: '21133a635c49',
    active: true,
    inUse: true,
    hasPackageZip: true,
    source: 'local',
    displayName: '星空两笔XY 【1.18】',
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

const _androidSettings = AndroidImeInputSettingsDto(
  hapticsEnabled: true,
  hapticIntensity: 42,
  enterKeyBehavior: 'system',
  keyPreviewEnabled: true,
  longPressDelayMs: 300,
  keyboardHeightScale: 100,
  deleteSpeed: 'standard',
  englishMode: 'schema',
  backspaceGestureMode: 'immediate',
  keyboardHeightDp: 238,
  candidateBarHeightDp: 50,
  swipeThresholdDp: 34,
  keySoundEnabled: false,
  keySoundVolume: 100,
  keyHintVisible: true,
  mnemonicHintsEnabled: false,
  flickKeysEnabled: true,
  numberRowEnabled: false,
  candidateFontScale: 1,
  doubleSpacePeriodEnabled: true,
  symbolAutoReturn: false,
  phrases: ['好的'],
  clipboardHistoryEnabled: true,
  clipboardHistoryLimit: 50,
  clipboardSuggestionEnabled: true,
  clipboardSuggestionTimeoutSec: 30,
  clipboardReturnAfterPaste: true,
  clipboardHideSensitive: true,
  floatingPortraitEnabled: false,
  floatingPortraitScale: 88,
  floatingLandscapeEnabled: true,
  floatingLandscapeScale: 72,
  message: '',
);

StartupSnapshot _validSnapshot(FakeCore core) {
  final previewTheme = _samplePreviewTheme(core);
  final previewKey = CandidatePanelPreviewCache.candidatePreviewCacheKey(
    colorScheme: _uiSettings.colorScheme,
    accentColor: _uiSettings.accentColor,
    cornerRadius: _uiSettings.cornerRadius,
    backgroundColor: _uiSettings.backgroundColor,
    fontSize: _uiSettings.fontSize,
    systemDark: false,
  );
  return StartupSnapshot(
    onboardingCompleted: true,
    inputEngine: 'rime',
    inputEngineEnabled: true,
    scheme: 'local-xkjd-xy',
    local: _xyLocal,
    currentSchemaId: 'xkjd_xy',
    schemas: _xySchemas,
    isolatedPackages: _xyIsolated,
    installedPackages: _xyInstalled,
    libjdAvailable: true,
    uiSettings: _uiSettings,
    activeThemeId: 'keytao.default',
    androidSettings: _androidSettings,
    candidatePageSize: 6,
    candidatePreviewKey: previewKey,
    candidatePreviewTheme: previewTheme,
    storageGranted: true,
    imeEnabled: true,
    userRoot: '/tmp/nonexistent-root',
  );
}

Future<void> _drainDeferredStartup(
  WidgetTester tester,
  AppController controller,
) async {
  for (var i = 0; i < 80 && controller.hasDeferredStartupPendingForTest; i++) {
    await tester.pump(Duration.zero);
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'first frame with stored state renders complete picture with no skeleton or grey buttons',
    (tester) async {
      final api = _StartupCore(
        initialLocal: _xyLocal,
        initialSchemas: _xySchemas,
        initialCurrentSchemaId: 'xkjd_xy',
        initialIsolated: _xyIsolated,
        initialInstalled: _xyInstalled,
      );
      final snapshot = _validSnapshot(api);
      api.syncPreviewCalls = 0;
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final initGate = Completer<BridgeInfo>();
      String? writtenSnapshot;
      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '',
        ),
        initializeBridge: () => initGate.future,
        initialStartupSnapshot: snapshot,
        android: _FakeAndroidHost(),
        writeStartupSnapshot: (json) async => writtenSnapshot = json,
      );
      addTearDown(controller.dispose);

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(KeyTaoApp(controller: controller));

      // First frame is complete immediately while bridge init is still pending!
      final currentCard = find.byKey(const ValueKey('workbench-current-card'));
      expect(find.text('星空两笔XY 【1.18】'), findsWidgets);
      expect(find.text('v21133a635c49'), findsOneWidget);
      expect(find.text('正在读取本机配置'), findsNothing);
      expect(find.text('正在读取输入方案'), findsNothing);
      expect(
        find.descendant(of: currentCard, matching: find.text('检测中')),
        findsNothing,
      );
      expect(find.byType(LoadingPulse), findsNothing);
      expect(find.byType(MobileKeyboardPreview), findsOneWidget);
      expect(api.syncPreviewCalls, 0);

      final deployButton = tester.widget<AppButton>(
        find.byKey(const ValueKey('input-deploy-button')),
      );
      expect(deployButton.onPress, isNotNull);

      final engineSelector = tester.widget<Segmented<String>>(
        find.byKey(const ValueKey('current-engine-selector')),
      );
      expect(engineSelector.onChanged, isNotNull);

      // Start background verification and complete bridge init.
      final startup = controller.retryStartup();
      initGate.complete(
        const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '/tmp/nonexistent-root',
        ),
      );
      await startup;
      await _drainDeferredStartup(tester, controller);

      expect(controller.showingCachedStartup, isFalse);
      expect(controller.startupStatus, isNull);
      expect(find.text('星空两笔XY 【1.18】'), findsWidgets);
      expect(writtenSnapshot, isNotNull);
      expect(StartupSnapshot.tryDecode(writtenSnapshot), isNotNull);
    },
  );

  testWidgets(
    'first frame without stored state shows normal startup progress and completes cleanly',
    (tester) async {
      final api = _StartupCore(
        initialLocal: _xyLocal,
        initialSchemas: _xySchemas,
        initialCurrentSchemaId: 'xkjd_xy',
        initialIsolated: _xyIsolated,
        initialInstalled: _xyInstalled,
      );
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final initGate = Completer<BridgeInfo>();
      String? saved;
      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '',
        ),
        initializeBridge: () => initGate.future,
        android: _FakeAndroidHost(),
        readStartupSnapshot: () async => null,
        writeStartupSnapshot: (json) async => saved = json,
      );
      addTearDown(controller.dispose);

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(KeyTaoApp(controller: controller));

      expect(find.text('正在读取本机配置'), findsOneWidget);
      expect(find.byType(LoadingPulse), findsAtLeastNWidgets(1));
      final deployButton = tester.widget<AppButton>(
        find.byKey(const ValueKey('input-deploy-button')),
      );
      expect(deployButton.onPress, isNull);

      final startup = controller.retryStartup();
      initGate.complete(
        const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '/tmp/nonexistent-root',
        ),
      );
      await startup;
      await _drainDeferredStartup(tester, controller);

      expect(find.text('星空两笔XY 【1.18】'), findsWidgets);
      expect(find.text('正在读取输入方案'), findsNothing);
      expect(saved, isNotNull);
    },
  );

  testWidgets(
    'first frame with broken stored state ignores corrupt file safely',
    (tester) async {
      expect(StartupSnapshot.tryDecode('{corrupt json'), isNull);
      expect(StartupSnapshot.tryDecode('{"version": 999}'), isNull);
      expect(
        StartupSnapshot.tryDecode('{"version": 1, "inputEngine": "invalid"}'),
        isNull,
      );

      final api = _StartupCore(
        initialLocal: _xyLocal,
        initialSchemas: _xySchemas,
        initialCurrentSchemaId: 'xkjd_xy',
        initialIsolated: _xyIsolated,
        initialInstalled: _xyInstalled,
      );
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '',
        ),
        initializeBridge: () async => const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '/tmp/nonexistent-root',
        ),
        initialStartupSnapshot: StartupSnapshot.tryDecode('{not valid'),
        android: _FakeAndroidHost(),
        readStartupSnapshot: () async => '{not valid',
        writeStartupSnapshot: (_) async {},
      );
      addTearDown(controller.dispose);

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(KeyTaoApp(controller: controller));
      expect(controller.showingCachedStartup, isFalse);
      expect(find.text('正在读取本机配置'), findsOneWidget);

      await controller.retryStartup();
      await _drainDeferredStartup(tester, controller);

      expect(controller.startupError, isNull);
      expect(find.text('星空两笔XY 【1.18】'), findsWidgets);
    },
  );

  testWidgets(
    'first frame with outdated stored state renders cached immediately and corrects after background check',
    (tester) async {
      const freshLocal = LocalSchemaDto(
        installed: true,
        deployed: false,
        buildAvailable: false,
        version: 'v1.4.10',
        schemas: ['keytao'],
        installedScheme: 'keytao',
        installedSchemeVersion: 'v1.4.10',
      );
      const freshSchemas = [SchemaDto(id: 'keytao', name: '键道6')];
      const freshIsolated = [
        IsolatedPackageDto(
          packageKey: 'keytao',
          displayName: '键道6',
          active: true,
          ready: false,
          schemas: freshSchemas,
        ),
      ];
      const freshInstalled = [
        InstalledPackageDto(
          schemeKey: 'keytao',
          version: 'v1.4.10',
          active: true,
          inUse: true,
          hasPackageZip: true,
          source: 'official',
          displayName: '键道6',
        ),
      ];
      final api = _StartupCore(
        initialLocal: freshLocal,
        initialSchemas: freshSchemas,
        initialCurrentSchemaId: 'keytao',
        initialIsolated: freshIsolated,
        initialInstalled: freshInstalled,
      );
      final staleSnapshot = _validSnapshot(api);
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final initGate = Completer<BridgeInfo>();
      String? saved;
      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '',
        ),
        initializeBridge: () => initGate.future,
        initialStartupSnapshot: staleSnapshot,
        android: _FakeAndroidHost(),
        writeStartupSnapshot: (json) async => saved = json,
      );
      addTearDown(controller.dispose);

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      await tester.pumpWidget(KeyTaoApp(controller: controller));
      // Frame 1 shows cached state immediately.
      expect(find.text('星空两笔XY 【1.18】'), findsWidgets);
      expect(find.text('未部署'), findsNothing);

      final startup = controller.retryStartup();
      initGate.complete(
        const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: '/tmp/nonexistent-root',
        ),
      );
      await startup;
      await _drainDeferredStartup(tester, controller);

      // Background check corrected the outdated state.
      expect(find.text('键道6'), findsWidgets);
      expect(find.text('vv1.4.10'), findsNothing);
      expect(find.text('v1.4.10'), findsOneWidget);
      expect(find.text('未部署'), findsOneWidget);
      final decoded = StartupSnapshot.tryDecode(saved);
      expect(decoded?.local?.installedScheme, 'keytao');
      expect(decoded?.local?.deployed, isFalse);
    },
  );

  test(
    'stale cached state waits for verification and never executes deploy, delete or sync against missing scheme',
    () async {
      // Actual disk state: scheme was already uninstalled externally.
      const emptyLocal = LocalSchemaDto(
        installed: false,
        deployed: false,
        buildAvailable: false,
        schemas: [],
      );
      final api = _StartupCore(
        initialLocal: emptyLocal,
        initialSchemas: const [],
        initialCurrentSchemaId: null,
        initialIsolated: const [],
        initialInstalled: const [],
      );
      final staleSnapshot = _validSnapshot(api);
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final initGate = Completer<BridgeInfo>();
      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '4.0.0-alpha.4',
          userRoot: '',
        ),
        initializeBridge: () => initGate.future,
        initialStartupSnapshot: staleSnapshot,
        writeStartupSnapshot: (_) async {},
      );
      addTearDown(controller.dispose);

      final startup = controller.retryStartup();
      // User triggers deploy, remove, and sync while stale state is visible.
      final deployFuture = controller.deploy();
      final removeFuture = controller.removeSchemePackage('local-xkjd-xy');
      final syncFuture = controller.syncRimeUserData();

      // None of the mutating bridge calls run before verification finishes.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(api.deployCalls, 0);
      expect(api.removeCalls, 0);
      expect(api.syncCalls, 0);

      initGate.complete(
        const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: '4.0.0-alpha.4',
          userRoot: '/tmp/nonexistent-root',
        ),
      );
      await startup;
      expect(await deployFuture, isFalse);
      expect(await removeFuture, isFalse);
      expect(await syncFuture, isFalse);
      expect(api.deployCalls, 0);
      expect(api.removeCalls, 0);
      expect(api.syncCalls, 0);
      await controller.waitForDeferredStartupForTest();
    },
  );

  test(
    'resume with unchanged workspace change stamps skips redundant workspace reads without busy state',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('keytao-resume-');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final themeFile = File('${tempDir.path}/theme.yaml');
      await themeFile.writeAsString('themeId: keytao.default\n');

      final api = _StartupCore(
        initialLocal: _xyLocal,
        initialSchemas: _xySchemas,
        initialCurrentSchemaId: 'xkjd_xy',
        initialIsolated: _xyIsolated,
        initialInstalled: _xyInstalled,
      );
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final controller = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: tempDir.path,
        ),
        initializeBridge: () async => BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0-alpha.4',
          userRoot: tempDir.path,
        ),
        android: _FakeAndroidHost(),
        readStartupSnapshot: () async => null,
        writeStartupSnapshot: (_) async {},
      );
      addTearDown(controller.dispose);

      await controller.retryStartup();
      await controller.waitForDeferredStartupForTest();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final checksAfterStart = api.checkLocalCalls;
      final versionsAfterStart = api.componentVersionsCalls;

      var notifications = 0;
      var sawBusy = false;
      controller.addListener(() {
        notifications++;
        if (controller.busy) sawBusy = true;
      });

      controller.onResume();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(sawBusy, isFalse);
      expect(api.checkLocalCalls, checksAfterStart);
      expect(api.componentVersionsCalls, versionsAfterStart);
      expect(notifications, 0);

      // Modify a workspace file -> resume notices the change stamp and refreshes.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await themeFile.writeAsString('themeId: keytao.dark\n');
      controller.onResume();
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(sawBusy, isFalse);
      expect(api.checkLocalCalls, greaterThan(checksAfterStart));
      expect(api.componentVersionsCalls, versionsAfterStart);
    },
  );
}
