import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/builtin_schemes.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/features/settings/phone_ime_card.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore, missingAddon, deployedLocal;
import 'view_fixture.dart';

class _ChoiceCore extends FakeCore {
  _ChoiceCore({this.sizes = const {}, this.sizesFail = false});

  final Map<String, BigInt> sizes;
  final bool sizesFail;
  final List<String> downloadKeys = [];
  final List<(String, List<String>)> savedSchemas = [];
  final List<(String, String?)> switchedPackages = [];
  final List<String> appliedKeyboards = [];
  final List<(String, bool, String?)> addonInstalls = [];
  final List<String> importedDirs = [];
  bool downloadFailOnce = false;
  bool switchFailOnce = false;
  bool staleBuildOnAddonFinish = false;
  Completer<void>? downloadGate;
  int appUpdateChecks = 0;
  int checkLocalCalls = 0;
  int deployCalls = 0;
  void Function()? onBeforeSwitch;
  String activeKeyboardId = 'keytao.qwerty26';

  final Map<String, List<PackageSchemaDto>> schemasByKey = {
    'keytao': const [
      PackageSchemaDto(id: 'keytao', name: '键道6', selected: true),
      PackageSchemaDto(id: 'keytao-dz', name: '键道单字', selected: false),
      PackageSchemaDto(id: 'keytao-bj', name: '键道标点', selected: false),
    ],
    'rime_ice': const [
      PackageSchemaDto(id: 'rime_ice', name: '雾凇拼音', selected: true),
      PackageSchemaDto(id: 'double_pinyin', name: '自然码双拼', selected: true),
      PackageSchemaDto(id: 'double_pinyin_flypy', name: '小鹤双拼', selected: false),
    ],
    'wanxiang': const [
      PackageSchemaDto(id: 'wanxiang', name: '万象拼音', selected: true),
      PackageSchemaDto(id: 'wanxiang_pro', name: '万象 Pro', selected: false),
      PackageSchemaDto(id: 'wanxiang_mixed', name: '万象混输', selected: false),
    ],
    'rime_mint': const [
      PackageSchemaDto(id: 'rime_mint', name: '薄荷拼音', selected: true),
      PackageSchemaDto(id: 'rime_mint_flypy', name: '薄荷小鹤', selected: false),
      PackageSchemaDto(id: 'rime_mint_wubi', name: '薄荷五笔', selected: false),
    ],
    'rime_frost': const [
      PackageSchemaDto(id: 'rime_frost', name: '白霜拼音', selected: true),
      PackageSchemaDto(id: 'rime_frost_flypy', name: '白霜小鹤', selected: false),
      PackageSchemaDto(id: 'rime_frost_abc', name: '白霜智能ABC', selected: false),
    ],
    'local-rime-flypy': const [
      PackageSchemaDto(id: 'double_pinyin_flypy', name: '小鹤双拼', selected: true),
    ],
    'local-bundled-keytao-pinyin-t9': const [
      PackageSchemaDto(id: 'keytao_pinyin_t9', name: '九键拼音', selected: true),
    ],
  };

  final List<InstalledPackageDto> packages = [];
  // Matches crates/keytao-app-core/src/runtime_materialize.rs on a fresh install
  // where bundled rime-data/default.yaml exists and no scheme is installed yet.
  final List<IsolatedPackageDto> isolated = [
    const IsolatedPackageDto(
      packageKey: 'builtin/keytao',
      displayName: '键道6',
      active: false,
      ready: false,
      schemas: [SchemaDto(id: 'keytao', name: '键道6')],
    ),
  ];

  @override
  Future<LocalSchemaDto> crateApiCoreCheckLocalSchema() async {
    checkLocalCalls++;
    return super.crateApiCoreCheckLocalSchema();
  }

  @override
  Future<DeployResultDto> crateApiCoreDeployDefault() async {
    deployCalls++;
    return super.crateApiCoreDeployDefault();
  }

  @override
  Future<DeployResultDto> crateApiCoreDeployActivePackage({
    required FutureOr<String> Function() androidDeploy,
    String? packageKey,
    String? schemaId,
  }) async {
    deployCalls++;
    return super.crateApiCoreDeployActivePackage(
      androidDeploy: androidDeploy,
      packageKey: packageKey,
      schemaId: schemaId,
    );
  }

  @override
  Future<Map<String, BigInt>> crateApiCoreSchemeDownloadSizes() async {
    calls.add('schemeDownloadSizes');
    if (sizesFail) throw StateError('offline');
    return sizes;
  }

  @override
  Future<List<InstalledPackageDto>> crateApiCoreListInstalledPackages() async =>
      List.of(packages);

  @override
  Future<List<IsolatedPackageDto>> crateApiCoreIsolatedPackages() async =>
      List.of(isolated);

  @override
  Future<List<PackageSchemaDto>> crateApiCorePackageSchemas({
    required String schemeKey,
    bool? includeModelTranslators,
  }) async => schemasByKey[schemeKey] ?? const [];

  @override
  Future<bool> crateApiCoreSetPackageSchemas({
    required String schemeKey,
    required List<String> ids,
  }) async {
    savedSchemas.add((schemeKey, List.of(ids)));
    return true;
  }

  @override
  Future<void> crateApiCoreDownloadSchemePackage({
    required String schemeKey,
  }) async {
    downloadKeys.add(schemeKey);
    events.add(
      const BridgeEvent(
        kind: BridgeEventKind.installProgress,
        installProgress: InstallProgressDto(
          stage: 'downloading',
          percent: 50,
          message: '正在下载方案',
        ),
      ),
    );
    await downloadGate?.future;
    if (downloadFailOnce) {
      downloadFailOnce = false;
      throw StateError('网络连接中断');
    }
    packages.removeWhere((p) => p.schemeKey == schemeKey);
    packages.add(
      InstalledPackageDto(
        schemeKey: schemeKey,
        version: 'v1',
        active: false,
        inUse: false,
        hasPackageZip: true,
        supportsUserWords: true,
      ),
    );
    local = LocalSchemaDto(
      installed: true,
      deployed: local.deployed,
      buildAvailable: local.buildAvailable,
      version: local.version,
      schemas: local.schemas,
      installedScheme: local.installedScheme,
    );
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageRimeIce({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    addonInstalls.add(('rime_ice', installed, null));
    await downloadGate?.future;
    if (downloadFailOnce) {
      downloadFailOnce = false;
      throw StateError('网络连接中断');
    }
    rimeIceStatus = AddonStatusDto(
      installed: installed,
      deployed: false,
      version: installed ? '2026.01' : '',
      englishAvailable: false,
    );
    if (installed) {
      local = LocalSchemaDto(
        installed: true,
        deployed: staleBuildOnAddonFinish ? false : local.deployed,
        buildAvailable: staleBuildOnAddonFinish ? true : local.buildAvailable,
        version: local.version,
        schemas: local.schemas,
        installedScheme: staleBuildOnAddonFinish ? 'keytao' : local.installedScheme,
      );
    }
    return rimeIceStatus;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageRimeMint({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    addonInstalls.add(('rime_mint', installed, null));
    rimeMintStatus = AddonStatusDto(
      installed: installed,
      deployed: false,
      version: installed ? '2026.01' : '',
      englishAvailable: false,
    );
    return rimeMintStatus;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageRimeFrost({
    required bool installed,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    addonInstalls.add(('rime_frost', installed, null));
    rimeFrostStatus = AddonStatusDto(
      installed: installed,
      deployed: false,
      version: installed ? '2026.01' : '',
      englishAvailable: false,
    );
    return rimeFrostStatus;
  }

  @override
  Future<AddonStatusDto> crateApiCoreManageWanxiang({
    required bool installed,
    required String variant,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    addonInstalls.add(('wanxiang', installed, variant));
    wanxiangStatus = AddonStatusDto(
      installed: installed,
      deployed: false,
      version: installed ? 'v17' : '',
      englishAvailable: false,
    );
    if (installed) {
      local = LocalSchemaDto(
        installed: true,
        deployed: local.deployed,
        buildAvailable: local.buildAvailable,
        version: local.version,
        schemas: local.schemas,
        installedScheme: local.installedScheme,
      );
    }
    return wanxiangStatus;
  }

  @override
  Future<String> crateApiCoreImportLocalScheme({
    required String directoryPath,
    required String displayName,
    String? schemeKey,
    List<String>? selectedSchemas,
  }) async {
    importedDirs.add(directoryPath);
    final key = schemeKey ?? 'local-bundled-keytao-pinyin-t9';
    packages.removeWhere((p) => p.schemeKey == key);
    packages.add(
      InstalledPackageDto(
        schemeKey: key,
        version: null,
        active: false,
        inUse: false,
        hasPackageZip: true,
        supportsUserWords: false,
        source: 'local',
        displayName: displayName,
      ),
    );
    return key;
  }

  @override
  Future<void> crateApiCoreSwitchPackage({
    required String packageKey,
    String? schemaId,
    required FutureOr<String> Function() androidDeploy,
  }) async {
    onBeforeSwitch?.call();
    switchedPackages.add((packageKey, schemaId));
    if (switchFailOnce) {
      switchFailOnce = false;
      throw StateError('部署编译失败');
    }
    final defaultSchema =
        schemaId ??
        schemasByKey[packageKey]?.where((s) => s.selected).firstOrNull?.id ??
        packageKey;
    local = LocalSchemaDto(
      installed: true,
      deployed: true,
      buildAvailable: true,
      version: 'v1',
      schemas: [defaultSchema],
      installedScheme: packageKey,
    );
    previewSchemaList = SchemaListDto(
      current: defaultSchema,
      schemas: [SchemaDto(id: defaultSchema, name: defaultSchema)],
    );
    for (var i = 0; i < packages.length; i++) {
      final p = packages[i];
      packages[i] = InstalledPackageDto(
        schemeKey: p.schemeKey,
        version: p.version,
        active: p.schemeKey == packageKey,
        inUse: p.schemeKey == packageKey,
        hasPackageZip: p.hasPackageZip,
        supportsUserWords: p.supportsUserWords,
        source: p.source,
        displayName: p.displayName,
      );
    }
    isolated
      ..clear()
      ..add(
        IsolatedPackageDto(
          packageKey: packageKey,
          displayName: packageKey,
          active: true,
          ready: true,
          schemas: [SchemaDto(id: defaultSchema, name: defaultSchema)],
        ),
      );
    if (packageKey == 'rime_ice') {
      rimeIceStatus = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: '2026.01',
        englishAvailable: false,
      );
    } else if (packageKey == 'wanxiang') {
      wanxiangStatus = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: 'v17',
        englishAvailable: false,
      );
    } else if (packageKey == 'rime_mint') {
      rimeMintStatus = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: '2026.01',
        englishAvailable: false,
      );
    } else if (packageKey == 'rime_frost') {
      rimeFrostStatus = const AddonStatusDto(
        installed: true,
        deployed: true,
        version: '2026.01',
        englishAvailable: false,
      );
    }
  }

  List<KeyboardSummaryDto> _keyboards() => [
    KeyboardSummaryDto(
      id: 'keytao.qwerty26',
      name: '26 键',
      builtIn: true,
      current: activeKeyboardId == 'keytao.qwerty26',
      recommendedSchemas: const ['rime_ice', 'wanxiang', 'rime_mint', 'rime_frost', 'double_pinyin_flypy'],
      previewLayoutJson: '{}',
      hasMnemonics: false,
    ),
    KeyboardSummaryDto(
      id: 'keytao.keytao30',
      name: '键道 30 键',
      builtIn: true,
      current: activeKeyboardId == 'keytao.keytao30',
      recommendedSchemas: const ['keytao', 'xmjd', 'txjx', 'snow_jiandao'],
      previewLayoutJson: '{}',
      hasMnemonics: true,
    ),
    KeyboardSummaryDto(
      id: 'keytao.pinyin9',
      name: '拼音九键',
      builtIn: true,
      current: activeKeyboardId == 'keytao.pinyin9',
      recommendedSchemas: const ['keytao_pinyin_t9'],
      previewLayoutJson: '{}',
      hasMnemonics: false,
    ),
  ];

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      _keyboards();

  @override
  Future<KeyboardSummaryDto?> crateApiCoreGetRecommendedKeyboardForSchema({
    required String schemaId,
  }) async {
    for (final kb in _keyboards()) {
      if (kb.recommendedSchemas.contains(schemaId)) return kb;
    }
    return null;
  }

  @override
  Future<KeyboardSummaryDto> crateApiCoreApplyKeyboard({
    required String id,
  }) async {
    appliedKeyboards.add(id);
    activeKeyboardId = id;
    return _keyboards().firstWhere((kb) => kb.id == id);
  }

  @override
  Future<AppUpdateDto> crateApiCoreCheckAppUpdate() async {
    appUpdateChecks++;
    return const AppUpdateDto(
      hasUpdate: true,
      latestVersion: '4.0.1',
      currentVersion: '4.0.0',
      releaseUrl: 'https://keytao.rea.ink/install',
    );
  }

  @override
  Future<void> crateApiCoreCancelSchemeDownload() async {
    calls.add('cancelDownload');
  }
}

const _freshBuiltinKeytao = [
  IsolatedPackageDto(
    packageKey: 'builtin/keytao',
    displayName: '键道6',
    active: false,
    ready: false,
    schemas: [SchemaDto(id: 'keytao', name: '键道6')],
  ),
];

void main() {
  group('Trap 1 & Finding 1/5: onboarding gate and fresh synthetic builtin/keytao', () {
    for (final platform in const [
      BridgePlatform.macOs,
      BridgePlatform.android,
      BridgePlatform.ios,
      BridgePlatform.windows,
      BridgePlatform.linux,
    ]) {
      testWidgets('${platform.name} keeps saved completed=true without schemes', (
        tester,
      ) async {
        final c = ViewController(platform)
          ..local = const LocalSchemaDto(
            installed: false,
            deployed: false,
            schemas: [],
          )
          ..installedPackages = const []
          ..isolatedPackages = _freshBuiltinKeytao
          ..addon = missingAddon
          ..wanxiang = missingAddon
          ..initialOnboardingCompleted = true;
        addTearDown(c.dispose);
        await tester.pumpWidget(KeyTaoApp(controller: c));
        c.notifyListeners();
        await tester.pumpAndSettle();

        expect(find.byType(OnboardingPage), findsNothing);
        expect(find.byType(AppShell), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }

    for (final platform in const [
      BridgePlatform.windows,
      BridgePlatform.linux,
      BridgePlatform.macOs,
      BridgePlatform.android,
      BridgePlatform.ios,
    ]) {
      testWidgets(
        '${platform.name} fresh install with synthetic builtin/keytao keeps 选择方案 open',
        (tester) async {
          final c = ViewController(platform)
            ..local = const LocalSchemaDto(
              installed: false,
              deployed: false,
              buildAvailable: false,
              schemas: [],
            )
            ..installedPackages = const []
            ..isolatedPackages = _freshBuiltinKeytao
            ..addon = missingAddon
            ..wanxiang = missingAddon
            ..initialOnboardingCompleted = false;
          if (platform == BridgePlatform.macOs) {
            c.macosIme = const MacosImeStatusDto(
              installed: true,
              appPath: '/Library/Input Methods/KeyTao.app',
              message: '',
            );
          } else if (platform == BridgePlatform.android) {
            c.ime = {'enabled': true, 'selected': true, 'canShowPicker': true};
            c.storage = {
              'granted': true,
              'writable': true,
              'canOpenSettings': true,
            };
          } else if (platform == BridgePlatform.ios) {
            c.iosKeyboardEnabled = true;
            c.iosKeyboardFullAccess = true;
          }
          addTearDown(c.dispose);

          expect(c.hasLocalScheme, isFalse);
          expect(c.setupSchemeReady, isFalse);
          await tester.pumpWidget(KeyTaoApp(controller: c));
          c.notifyListeners();
          await tester.pumpAndSettle();

          expect(find.byType(OnboardingPage), findsOneWidget);
          expect(find.byKey(const ValueKey('setup-chooseScheme')), findsOneWidget);
          expect(find.widgetWithText(AppButton, '跳过'), findsOneWidget);
          expect(find.widgetWithText(AppButton, '完成'), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  });

  group('Finding 3: undeployed downloads keep step open and retry skips redownload', () {
    testWidgets(
      'deploy failure stays open across card taps and restart, and retries without redownloading',
      (tester) async {
        final core = _ChoiceCore()
          ..local = const LocalSchemaDto(
            installed: false,
            deployed: false,
            buildAvailable: false,
            schemas: [],
          )
          ..switchFailOnce = true;
        RustLib.initMock(api: core);
        addTearDown(RustLib.dispose);

        final c = AppController(
          info: const BridgeInfo(
            platform: BridgePlatform.windows,
            appVersion: '4.0.0',
            userRoot: '/tmp/keytao-test-win-retry',
          ),
        );
        addTearDown(c.dispose);

        // Fresh state from core has synthetic builtin/keytao -> not ready.
        await c.refreshState();
        expect(c.isolatedPackages.single.packageKey, 'builtin/keytao');
        expect(c.hasLocalScheme, isFalse);
        expect(c.setupSchemeReady, isFalse);

        // 1. CDN package (keytao): download succeeds, switchPackage fails.
        expect(await c.installSetupScheme(), isFalse);
        expect(core.downloadKeys, ['keytao']);
        expect(c.installedPackageFor('keytao')?.hasPackageZip, isTrue);
        expect(c.hasLocalScheme, isFalse);
        expect(c.setupSchemeReady, isFalse);

        // Tapping another card / switching tab clears error, but step MUST stay open.
        c.selectSetupScheme('xmjd');
        expect(c.setupInstallError, isNull);
        expect(c.setupSchemeReady, isFalse);
        c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
        expect(c.setupSchemeReady, isFalse);

        // Restarting (new controller reading the same core) still sees step open.
        final restarted = AppController(
          info: const BridgeInfo(
            platform: BridgePlatform.windows,
            appVersion: '4.0.0',
            userRoot: '/tmp/keytao-test-win-retry',
          ),
        );
        addTearDown(restarted.dispose);
        await restarted.refreshState();
        expect(restarted.installedPackageFor('keytao')?.hasPackageZip, isTrue);
        expect(restarted.hasLocalScheme, isFalse);
        expect(restarted.setupSchemeReady, isFalse);

        // Retry keytao: deploys without downloading again!
        expect(await restarted.installSetupScheme(), isTrue);
        expect(core.downloadKeys, ['keytao']);
        expect(restarted.hasLocalScheme, isTrue);
        expect(restarted.setupSchemeReady, isTrue);

        // 2. Addon (rime_ice): download succeeds, switchPackage fails, retry skips manageRimeAddon.
        core.local = const LocalSchemaDto(
          installed: false,
          deployed: false,
          buildAvailable: false,
          schemas: [],
        );
        core.isolated
          ..clear()
          ..addAll(_freshBuiltinKeytao);
        core.switchFailOnce = true;
        restarted.selectSetupSchemeTab(SetupSchemeTab.pinyin);
        expect(restarted.setupSelectedScheme, 'rime_ice');
        expect(await restarted.installSetupScheme(), isFalse);
        expect(core.addonInstalls, [('rime_ice', true, null)]);
        expect(restarted.hasLocalScheme, isFalse);
        expect(restarted.setupSchemeReady, isFalse);

        expect(await restarted.installSetupScheme(), isTrue);
        expect(core.addonInstalls, [('rime_ice', true, null)]);
        expect(restarted.setupSchemeReady, isTrue);

        // 3. Wanxiang: download succeeds, switchPackage fails, retry skips manageWanxiang.
        core.local = const LocalSchemaDto(
          installed: false,
          deployed: false,
          buildAvailable: false,
          schemas: [],
        );
        core.isolated
          ..clear()
          ..addAll(_freshBuiltinKeytao);
        core.switchFailOnce = true;
        restarted.selectSetupScheme('wanxiang');
        expect(await restarted.installSetupScheme(), isFalse);
        expect(
          core.addonInstalls.where((e) => e.$1 == 'wanxiang'),
          [('wanxiang', true, 'base')],
        );
        expect(restarted.setupSchemeReady, isFalse);

        expect(await restarted.installSetupScheme(), isTrue);
        expect(
          core.addonInstalls.where((e) => e.$1 == 'wanxiang'),
          [('wanxiang', true, 'base')],
        );
        expect(restarted.setupSchemeReady, isTrue);
      },
    );
  });

  group('Trap 2: existing scheme on disk makes 选择方案 complete without auto-download', () {
    testWidgets('Android reinstall with scheme in /storage/emulated/0/rime', (
      tester,
    ) async {
      final core = _ChoiceCore()..local = deployedLocal;
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = ViewController(BridgePlatform.android)
        ..ime = {'enabled': true, 'selected': true, 'canShowPicker': true}
        ..storage = {'granted': true, 'writable': true, 'canOpenSettings': true}
        ..local = deployedLocal;
      addTearDown(c.dispose);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: OnboardingPage(controller: c, onFinished: () {}),
        ),
      );
      await tester.pumpAndSettle();

      expect(core.downloadKeys, isEmpty);
      expect(core.addonInstalls, isEmpty);
      expect(find.widgetWithText(AppButton, '完成'), findsOneWidget);
      final finishBtn = tester.widget<AppButton>(
        find.widgetWithText(AppButton, '完成'),
      );
      expect(finishBtn.rank, ButtonRank.primary);
      expect(finishBtn.onPress, isNotNull);
    });
  });

  group('Trap 3 & 4: >2-schema auto-selection in guide vs dialog in library + phone keyboard', () {
    test('rime_ice & wanxiang in guide save preselected schemas without dialog, activate, and apply mobile keyboard', () async {
      final core = _ChoiceCore()
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: []);
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: '4.0.0',
          userRoot: '/tmp/keytao-test-ios',
        ),
      )..iosKeyboardEnabled = true
       ..iosKeyboardFullAccess = true;
      addTearDown(c.dispose);

      // Library path MUST still defer to the schema selection dialog.
      expect(await c.manageRimeAddon('rime_ice', true), isTrue);
      expect(c.hasPendingSchemaSelectionPrompt, isTrue);
      c.takePendingSchemaSelectionPrompt();

      // Guide path for rime_ice: no dialog, preselected saved to disk, activated.
      core.savedSchemas.clear();
      core.switchedPackages.clear();
      core.addonInstalls.clear();
      core.rimeIceStatus = missingAddon;
      c.rimeAddons['rime_ice']!.status = missingAddon;

      c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
      expect(c.setupSelectedScheme, 'rime_ice');
      expect(await c.installSetupScheme(), isTrue);
      expect(c.hasPendingSchemaSelectionPrompt, isFalse);
      expect(core.addonInstalls, [('rime_ice', true, null)]);
      expect(core.savedSchemas.single.$1, 'rime_ice');
      expect(core.savedSchemas.single.$2, ['rime_ice', 'double_pinyin']);
      expect(core.switchedPackages, [('rime_ice', null)]);
      expect(c.local?.installedScheme, 'rime_ice');

      // Guide path for wanxiang (基础版): no dialog, preselected saved, activated.
      core.savedSchemas.clear();
      core.switchedPackages.clear();
      core.addonInstalls.clear();
      c.selectSetupScheme('wanxiang');
      expect(await c.installSetupScheme(), isTrue);
      expect(c.hasPendingSchemaSelectionPrompt, isFalse);
      expect(core.addonInstalls, [('wanxiang', true, 'base')]);
      expect(core.savedSchemas.single.$1, 'wanxiang');
      expect(core.savedSchemas.single.$2, ['wanxiang']);
      expect(core.switchedPackages, [('wanxiang', null)]);

      // Guide path for rime_mint, rime_frost, local-rime-flypy reuse their exact paths.
      for (final (key, expectedAddon) in const [
        ('rime_mint', true),
        ('rime_frost', true),
        ('local-rime-flypy', false),
      ]) {
        core.savedSchemas.clear();
        core.switchedPackages.clear();
        core.addonInstalls.clear();
        core.downloadKeys.clear();
        c.selectSetupScheme(key);
        expect(await c.installSetupScheme(), isTrue);
        expect(c.hasPendingSchemaSelectionPrompt, isFalse);
        if (expectedAddon) {
          expect(core.addonInstalls, [(key, true, null)]);
        } else {
          expect(core.downloadKeys, [key]);
        }
        expect(core.switchedPackages, [(key, null)]);
      }

      // Guide path for 键道6 on iOS: activates keytao and loads keytao.keytao30 keyboard!
      core.savedSchemas.clear();
      core.switchedPackages.clear();
      core.appliedKeyboards.clear();
      c.selectSetupSchemeTab(SetupSchemeTab.jiandao);
      expect(c.setupSelectedScheme, 'keytao');
      expect(await c.installSetupScheme(), isTrue);
      expect(c.hasPendingSchemaSelectionPrompt, isFalse);
      expect(core.downloadKeys, contains('keytao'));
      expect(core.savedSchemas.single.$1, 'keytao');
      expect(core.savedSchemas.single.$2, ['keytao']);
      expect(core.switchedPackages, [('keytao', null)]);
      expect(core.appliedKeyboards, contains('keytao.keytao30'));
    });

    test('offline bundled 九键拼音 installs via addBundledScheme and loads keytao.pinyin9', () async {
      final dir = await Directory.systemTemp.createTemp('keytao-t9-test-');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/luna_pinyin.dict.yaml').writeAsString('# dict\n');

      final core = _ChoiceCore(sizesFail: true)
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: []);
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: '4.0.0',
          userRoot: dir.path,
          bundledSchemeDirectory: dir.path,
        ),
      )..iosKeyboardEnabled = true
       ..iosKeyboardFullAccess = true;
      addTearDown(c.dispose);

      // Even if manifest sizes fail (offline), 九键拼音 installs cleanly.
      await c.refreshSchemeDownloadSizes();
      expect(c.schemeDownloadSizes, isEmpty);

      c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
      c.selectSetupScheme('local-bundled-keytao-pinyin-t9');
      expect(await c.installSetupScheme(), isTrue);
      expect(core.importedDirs, hasLength(1));
      expect(core.switchedPackages, [('local-bundled-keytao-pinyin-t9', null)]);
      expect(core.appliedKeyboards, contains('keytao.pinyin9'));
    });
  });

  group('Trap 5: setupReady keeps PhoneImeCard ready and 跳过 enters the App', () {
    testWidgets('Android PhoneImeCard stays ready with no scheme and 跳过 finishes onboarding', (
      tester,
    ) async {
      final c = ViewController(BridgePlatform.android)
        ..ime = {'enabled': true, 'selected': true, 'canShowPicker': true}
        ..storage = {'granted': true, 'writable': true, 'canOpenSettings': true}
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: [])
        ..installedPackages = const []
        ..isolatedPackages = const []
        ..addon = missingAddon
        ..wanxiang = missingAddon;
      addTearDown(c.dispose);

      expect(c.setupReady, isTrue);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: PhoneImeCard(controller: c),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('KeyTao 已就绪'), findsOneWidget);
      expect(find.text(AppStrings.needsSetup), findsNothing);

      // Now in onboarding with no scheme: button is 跳过 (secondary) and leads into AppShell.
      final core = _ChoiceCore()..onboardingCompleted = false;
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: false),
        ),
      );
      await tester.pumpAndSettle();

      final skipFinder = find.widgetWithText(AppButton, '跳过');
      expect(skipFinder, findsOneWidget);
      final skipBtn = tester.widget<AppButton>(skipFinder);
      expect(skipBtn.rank, ButtonRank.secondary);
      await tester.tap(skipFinder);
      await tester.pumpAndSettle();

      expect(find.byType(OnboardingPage), findsNothing);
      expect(find.byType(AppShell), findsOneWidget);
      expect(core.onboardingWrites, 1);
    });
  });

  group('Trap 7: setOnboardingBlocking holds back updates and sync dialogs on Windows/Linux', () {
    testWidgets('Windows holds back update check and sync dialog until guide finishes', (
      tester,
    ) async {
      final core = _ChoiceCore()
        ..onboardingCompleted = false
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: []);
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = ViewController(BridgePlatform.windows)
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: [])
        ..installedPackages = const []
        ..isolatedPackages = const []
        ..addon = missingAddon
        ..wanxiang = missingAddon
        ..appUpdate = const AppUpdateDto(
          hasUpdate: true,
          latestVersion: '4.0.1',
          currentVersion: '4.0.0',
          releaseUrl: 'https://keytao.rea.ink/install',
        )
        ..pendingCloudActiveScheme = 'keytao';
      addTearDown(c.dispose);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: false),
        ),
      );
      await tester.pumpAndSettle();

      expect(c.onboardingBlocking, isTrue);
      expect(find.byType(OnboardingPage), findsOneWidget);
      expect(find.text('启用键道6？'), findsNothing);
      expect(find.text(AppStrings.appUpdate), findsNothing);

      await tester.tap(find.widgetWithText(AppButton, '跳过'));
      await tester.pumpAndSettle();

      expect(c.onboardingBlocking, isFalse);
      expect(find.byType(AppShell), findsOneWidget);
      expect(find.text('启用键道6？'), findsOneWidget);
    });
  });

  group('Trap 6 & full path: choose -> install -> progress -> error/retry -> active', () {
    testWidgets('desktop choose -> error & retry keeping selection -> install -> active -> finish', (
      tester,
    ) async {
      final gate = Completer<void>();
      final core = _ChoiceCore(
        sizes: {
          'keytao': BigInt.from(1688577),
          'xmjd': BigInt.from(12856979),
          'rime_ice': BigInt.from(16050491),
          'local-rime-flypy': BigInt.from(23475),
        },
      )
        ..onboardingCompleted = false
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: [])
        ..downloadFailOnce = true
        ..downloadGate = gate;
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = ViewController(BridgePlatform.macOs)
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: [])
        ..installedPackages = const []
        ..isolatedPackages = const []
        ..addon = missingAddon
        ..wanxiang = missingAddon
        ..schemeDownloadSizes = {
          'keytao': BigInt.from(1688577),
          'xmjd': BigInt.from(12856979),
          'rime_ice': BigInt.from(16050491),
          'local-rime-flypy': BigInt.from(23475),
        };
      addTearDown(c.dispose);

      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 820);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: false),
        ),
      );
      await tester.pumpAndSettle();

      // Default tab is 键道 with 键道6 chosen, size shown from manifest.
      expect(find.text('键道6'), findsOneWidget);
      expect(find.text('1.7 MB'), findsOneWidget);
      expect(find.text('九键拼音'), findsNothing);

      // Switch to 拼音 tab -> 雾凇拼音 chosen by default, 小鹤双拼 shows 24 KB.
      await tester.tap(find.text('拼音').last);
      await tester.pumpAndSettle();
      expect(c.setupSelectedScheme, 'rime_ice');
      expect(find.text('16.1 MB'), findsOneWidget);
      expect(find.text('24 KB'), findsOneWidget);
      expect(find.text('九键拼音'), findsNothing);

      // Tap 安装并使用 -> progress replaces button, second call is ignored.
      await tester.tap(find.widgetWithText(AppButton, '安装并使用'));
      await tester.pump();
      expect(find.byType(AppProgress), findsOneWidget);
      expect(find.widgetWithText(AppButton, '安装并使用'), findsNothing);
      expect(await c.installSetupScheme(), isFalse);

      // Rotate / shrink to narrow compact width mid-install: state & progress survive!
      tester.view.physicalSize = const Size(390, 844);
      await tester.pump();
      expect(c.setupSchemeTab, SetupSchemeTab.pinyin);
      expect(c.setupSelectedScheme, 'rime_ice');
      expect(find.byType(AppProgress), findsOneWidget);

      // First attempt fails halfway -> error & 重试 shown, choice stays 雾凇拼音!
      tester.view.physicalSize = const Size(1200, 820);
      gate.complete();
      await tester.pumpAndSettle();
      expect(c.setupSchemeTab, SetupSchemeTab.pinyin);
      expect(c.setupSelectedScheme, 'rime_ice');
      expect(find.textContaining('网络连接中断'), findsOneWidget);
      expect(find.widgetWithText(AppButton, '重试'), findsOneWidget);

      // Tap 重试 -> succeeds, activates rime_ice, 继续 -> 完成 enters App!
      core.downloadGate = null;
      await tester.tap(find.widgetWithText(AppButton, '重试'));
      await tester.pumpAndSettle();
      expect(c.setupInstallError, isNull);
      expect(core.switchedPackages, [('rime_ice', null)]);
      expect(find.widgetWithText(AppButton, '继续'), findsOneWidget);

      await tester.tap(find.widgetWithText(AppButton, '继续'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(AppButton, '完成'));
      await tester.pumpAndSettle();
      expect(find.byType(AppShell), findsOneWidget);
    });
  });

  group('Finding 2: recommended keyboard respects existing or unreadable keyboard.yaml', () {
    testWidgets(
      'existing keyboard.yaml is never overwritten and prompts in AppShell after guide',
      (tester) async {
        final dir = Directory.systemTemp.createTempSync('keytao-kb-existing-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final kbFile = File('${dir.path}/keyboard.yaml');
        const originalYaml = '# hand-edited user keyboard\nid: custom.kb\n';
        kbFile.writeAsStringSync(originalYaml);

        final core = _ChoiceCore()
          ..onboardingCompleted = false
          ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: []);
        RustLib.initMock(api: core);
        addTearDown(RustLib.dispose);

        final c = AppController(
          info: BridgeInfo(
            platform: BridgePlatform.ios,
            appVersion: '4.0.0',
            userRoot: dir.path,
          ),
        )
          ..iosKeyboardEnabled = true
          ..iosKeyboardFullAccess = true
          ..initialOnboardingCompleted = false;
        addTearDown(c.dispose);

        final installed = await tester.runAsync(() => c.installSetupScheme());
        expect(installed, isTrue);
        expect(core.appliedKeyboards, isEmpty);
        expect(kbFile.readAsStringSync(), originalYaml);
        expect(c.pendingRecommendedKeyboards.map((k) => k.id), ['keytao.keytao30']);

        await tester.pumpWidget(
          KeyTaoApp(
            controller: c,
            initialOnboarding: const OnboardingDto(completed: false),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('recommended-keyboard-dialog')), findsNothing);

        await tester.tap(find.widgetWithText(AppButton, '完成'));
        await tester.pumpAndSettle();
        expect(find.byType(AppShell), findsOneWidget);
        expect(find.byKey(const ValueKey('recommended-keyboard-dialog')), findsOneWidget);
        expect(find.text('切换推荐键盘'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    test('unreadable keyboard.yaml counts as existing and is not overwritten', () async {
      final dir = await Directory.systemTemp.createTemp('keytao-kb-unreadable-');
      addTearDown(() => dir.delete(recursive: true));
      // A directory at keyboard.yaml cannot be read as a file.
      await Directory('${dir.path}/keyboard.yaml').create();

      final core = _ChoiceCore()
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: []);
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.ios,
          appVersion: '4.0.0',
          userRoot: dir.path,
        ),
      )
        ..iosKeyboardEnabled = true
        ..iosKeyboardFullAccess = true;
      addTearDown(c.dispose);

      expect(await c.installSetupScheme(), isTrue);
      expect(core.appliedKeyboards, isEmpty);
      expect(c.pendingRecommendedKeyboards.map((k) => k.id), ['keytao.keytao30']);
    });
  });

  group('Finding 4: Android addBundledScheme prepares bundled rime-data', () {
    test('installSetupScheme and direct library addBundledScheme unpack rime-data first', () async {
      final root = await Directory.systemTemp.createTemp('keytao-android-bundled-');
      addTearDown(() => root.delete(recursive: true));
      final rimeData = Directory('${root.path}/rime-data');
      var prepareCalls = 0;

      final host = _FakeAndroidHost(
        onPrepareRimeData: () async {
          prepareCalls++;
          await rimeData.create(recursive: true);
          await File('${rimeData.path}/luna_pinyin.dict.yaml').writeAsString('# dict\n');
          await File('${rimeData.path}/luna_pinyin.schema.yaml').writeAsString('# schema\n');
          await File('${rimeData.path}/stroke.dict.yaml').writeAsString('# stroke\n');
        },
      );

      final core = _ChoiceCore()
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: []);
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0',
          userRoot: root.path,
          bundledSchemeDirectory: rimeData.path,
        ),
        android: host,
      )
        ..ime = {'enabled': true, 'selected': true, 'canShowPicker': true}
        ..storage = {'granted': true, 'writable': true, 'canOpenSettings': true};
      addTearDown(c.dispose);

      // 1. Setup guide path: 九键拼音 on fresh Android with no unpacked rime-data yet.
      expect(await rimeData.exists(), isFalse);
      c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
      c.selectSetupScheme(t9BundledScheme.packageKey);
      expect(await c.installSetupScheme(), isTrue);
      expect(prepareCalls, 1);
      expect(core.importedDirs, hasLength(1));

      // 2. Library path: direct addBundledScheme without calling listBundledSchemes first.
      await rimeData.delete(recursive: true);
      expect(await rimeData.exists(), isFalse);
      await c.addBundledScheme(const BundledSchemeChoice('luna_pinyin', '朙月拼音'));
      expect(prepareCalls, 2);
      expect(core.importedDirs, hasLength(2));
    });
  });

  group('Finding 6: deferred actions wait while setupInstalling is true', () {
    test('auto-deploy does not race switchPackage between addon download and switch', () async {
      final core = _ChoiceCore()
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: [])
        ..staleBuildOnAddonFinish = true;
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.windows,
          appVersion: '4.0.0',
          userRoot: '/tmp/keytao-test-win-race',
        ),
      );
      addTearDown(c.dispose);

      c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
      expect(c.setupSelectedScheme, 'rime_ice');

      expect(await c.installSetupScheme(), isTrue);
      expect(core.deployCalls, 0);
      expect(core.switchedPackages, [('rime_ice', null)]);
    });

    test('onResume waits while setupInstalling is true and runs once afterwards', () async {
      final gate = Completer<void>();
      var resumeImeChecks = 0;
      int? resumeImeChecksAtSwitch;
      final host = _FakeAndroidHost(
        onPrepareRimeData: () async {},
        onImeStatus: () => resumeImeChecks++,
      );
      final core = _ChoiceCore()
        ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: [])
        ..downloadGate = gate
        ..onBeforeSwitch = () {
          resumeImeChecksAtSwitch = resumeImeChecks;
        };
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.android,
          appVersion: '4.0.0',
          userRoot: '/tmp/keytao-test-android-race',
        ),
        android: host,
      )
        ..ime = {'enabled': true, 'selected': true, 'canShowPicker': true}
        ..storage = {'granted': true, 'writable': true, 'canOpenSettings': true};
      addTearDown(c.dispose);

      c.selectSetupSchemeTab(SetupSchemeTab.pinyin);
      final installFuture = c.installSetupScheme();
      await Future<void>.delayed(Duration.zero);
      expect(c.setupInstalling, isTrue);

      c.onResume();
      gate.complete();
      expect(await installFuture, isTrue);

      expect(resumeImeChecksAtSwitch, 0);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(resumeImeChecks, 1);
    });
  });

  group('Finding 8: migration error on Windows/Linux does not keep onboardingBlocking stuck', () {
    for (final platform in const [BridgePlatform.windows, BridgePlatform.linux]) {
      testWidgets('${platform.name} clears onboardingBlocking when migrationError is set', (
        tester,
      ) async {
        final c = ViewController(platform)
          ..local = const LocalSchemaDto(installed: false, deployed: false, schemas: [])
          ..installedPackages = const []
          ..isolatedPackages = _freshBuiltinKeytao
          ..addon = missingAddon
          ..wanxiang = missingAddon
          ..initialOnboardingCompleted = false
          ..pendingCloudActiveScheme = 'keytao';
        addTearDown(c.dispose);

        await tester.pumpWidget(KeyTaoApp(controller: c));
        await tester.pump();
        expect(c.onboardingBlocking, isTrue);

        c
          ..migrationError = '方案目录迁移失败：Permission denied'
          ..notifyListeners();
        await tester.pumpAndSettle();

        expect(c.onboardingBlocking, isFalse);
        expect(find.byType(OnboardingPage), findsNothing);
        final shell = tester.widget<AppShell>(find.byType(AppShell));
        expect(shell.onboardingReady, isTrue);
        expect(find.text('启用键道6？'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  });
}

class _FakeAndroidHost extends AndroidHost {
  _FakeAndroidHost({required this.onPrepareRimeData, this.onImeStatus});

  final Future<void> Function() onPrepareRimeData;
  final void Function()? onImeStatus;

  @override
  Future<void> prepareRimeData() => onPrepareRimeData();

  @override
  Future<Map<String, dynamic>> imeStatus() async {
    onImeStatus?.call();
    return const {'enabled': true, 'selected': true, 'canShowPicker': true};
  }

  @override
  Future<Map<String, dynamic>> storagePermissionStatus() async => const {
    'granted': true,
    'writable': true,
    'canOpenSettings': true,
  };

  @override
  Future<Map<String, dynamic>> voiceInputStatus() async => const {
    'enabled': false,
    'permissionGranted': false,
    'available': false,
  };

  @override
  Future<Map<String, dynamic>> deployImeData() async => const {'ok': true};
}
