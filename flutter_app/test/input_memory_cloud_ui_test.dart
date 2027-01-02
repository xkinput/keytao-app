import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/cloud_consent_dialog.dart';
import 'package:keytao/src/ui/cloud_sync_format.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/ai_page.dart';
import 'package:keytao/src/ui/features/ai/ai_workbench_card.dart';
import 'package:keytao/src/ui/features/ai/input_memory_card.dart';
import 'package:keytao/src/ui/features/ai/purchase_dialog.dart';
import 'package:keytao/src/ui/features/library/account_card.dart';
import 'package:keytao/src/ui/features/library/cloud_items_sheet.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/settings/desktop_settings.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart';
import 'package:keytao/src/ui/notices.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;
import 'view_fixture.dart';

class _CloudTestCore extends FakeCore {
  AccountUserDto? sessionUser;
  bool followAccountSyncState = true;
  Object? setCloudItemError;
  Object? downloadCloudItemError;
  Object? syncCloudItemsError;
  Object? fetchSchemeProfileError;
  Object? syncInputMemoryError;
  bool setCloudItemReturnsFull = false;
  CloudItemDto? setCloudItemConflictCopy;
  List<Map<String, dynamic>> aiPlans = const [];
  Completer<String>? fetchSchemeProfileGate;
  Future<CloudItemsSyncResultDto> Function(bool force)? onSyncCloudItems;
  Future<InputMemoryStateDto> Function(bool force)? onSyncInputMemory;
  List<ThemeSummaryDto> themeLibrary = const [
    ThemeSummaryDto(
      id: 'keytao.blank',
      name: '默认',
      builtIn: true,
      category: 'simple',
      current: true,
      light: ThemePreviewColorsDto(
        background: '#FFFFFF',
        foreground: '#111111',
        accent: '#3B73D9',
      ),
      dark: ThemePreviewColorsDto(
        background: '#111111',
        foreground: '#FFFFFF',
        accent: '#3B73D9',
      ),
    ),
  ];
  ThemeAdjustmentsDto themeAdjustments = const ThemeAdjustmentsDto();
  List<KeyboardSummaryDto> keyboardLibrary = const [];

  @override
  Future<AccountUserDto?> crateApiCoreAccountSession() async => sessionUser;

  @override
  Future<AccountUserDto> crateApiCoreAccountExchangePkce({
    required String code,
    required String codeVerifier,
  }) async {
    calls.add('exchangePkce:$code');
    sessionUser = const AccountUserDto(id: 42, nickname: '浏览器用户');
    return sessionUser!;
  }

  @override
  Future<AccountUserDto> crateApiCoreAccountLogin({
    required String name,
    required String password,
  }) async {
    calls.add('login:$name');
    sessionUser = const AccountUserDto(id: 42, nickname: '测试用户');
    inputMemoryState = InputMemoryStateDto(
      enabled: inputMemoryState.enabled,
      localCount: inputMemoryState.localCount,
      cloudCount: inputMemoryState.localCount,
      lastSyncedAt: DateTime.now().toUtc().toIso8601String(),
      consent: 'yes',
      otherAccount: false,
      syncing: false,
      reminder: null,
    );
    return sessionUser!;
  }

  @override
  Future<void> crateApiCoreAccountLogout() async {
    calls.add('logout');
    sessionUser = null;
  }

  @override
  Future<String> crateApiCoreGetSchemeSyncState() async => jsonEncode({
    'follow_account_sync': followAccountSyncState,
    'synced_schemes': const <String>[],
    'settings': const <String, dynamic>{},
  });

  @override
  Future<String> crateApiCoreSetSchemeSyncPreferences({
    bool? followAccountSync,
    String? schemeKey,
    bool? sync_,
    String? settingsJson,
  }) async {
    if (followAccountSync != null) {
      followAccountSyncState = followAccountSync;
    }
    return crateApiCoreGetSchemeSyncState();
  }

  @override
  Future<String> crateApiCoreFetchSchemeProfile() async {
    calls.add('fetchSchemeProfile');
    if (fetchSchemeProfileGate case final gate?) {
      return gate.future;
    }
    if (fetchSchemeProfileError case final err?) {
      throw err;
    }
    return jsonEncode({'profile': null, 'updateAt': null});
  }

  @override
  Future<String> crateApiCoreExportSchemeProfile() async => jsonEncode({
    'version': 1,
    'active_scheme': 'keytao',
    'packages': const <dynamic>[],
    'settings': const <String, dynamic>{},
  });

  @override
  Future<String> crateApiCoreListCloudPackages() async => '[]';

  @override
  Future<List<ThemeSummaryDto>> crateApiCoreGetThemeLibrary() async {
    calls.add('getThemeLibrary');
    return themeLibrary;
  }

  @override
  Future<ThemeAdjustmentsDto> crateApiCoreGetThemeAdjustments() async {
    calls.add('getThemeAdjustments');
    return themeAdjustments;
  }

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async {
    calls.add('getKeyboardLibrary');
    return keyboardLibrary;
  }

  @override
  Future<ImeUiSettingsDto> crateApiCoreGetImeUiSettings() async {
    calls.add('getImeUiSettings');
    return super.crateApiCoreGetImeUiSettings();
  }

  @override
  Future<String> crateApiCoreFetchAiEntitlement() async => jsonEncode({
    'status': 'ACTIVE',
    'tier': 'lite',
    'planName': '轻享版 Lite',
    'plans': aiPlans,
    'channels': const {'redeemCode': true},
    'usage': {
      'remaining': {
        'dailyPredict': 100,
        'dailyTransform': 20,
        'monthlyPredict': 1000,
        'monthlyTransform': 100,
      },
      'limits': {
        'dailyPredict': 300,
        'dailyTransform': 20,
        'monthlyPredict': 6000,
        'monthlyTransform': 300,
      },
      'bonus': {'predict': 0, 'transform': 0},
    },
  });

  @override
  Future<CloudItemsSyncResultDto> crateApiCoreSyncCloudItems({
    required bool force,
  }) async {
    if (onSyncCloudItems case final handler?) {
      calls.add('syncCloudItems:$force');
      return handler(force);
    }
    if (syncCloudItemsGate case final gate?) {
      calls.add('syncCloudItems:$force');
      return gate.future;
    }
    if (syncCloudItemsError case final err?) {
      calls.add('syncCloudItems:$force');
      throw err;
    }
    return super.crateApiCoreSyncCloudItems(force: force);
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreSyncInputMemory({
    required bool force,
  }) async {
    calls.add('syncInputMemory:$force');
    if (onSyncInputMemory case final handler?) {
      return handler(force);
    }
    if (syncInputMemoryGate case final gate?) {
      return gate.future;
    }
    if (syncInputMemoryError case final err?) {
      throw err;
    }
    return inputMemoryState;
  }

  @override
  Future<CloudItemDto> crateApiCoreDownloadCloudItem({
    required String kind,
    required String key,
  }) async {
    if (downloadCloudItemError case final err?) {
      calls.add('downloadCloudItem:$kind:$key');
      throw err;
    }
    return super.crateApiCoreDownloadCloudItem(kind: kind, key: key);
  }

  @override
  Future<CloudItemDto> crateApiCoreSetCloudItemSynced({
    required String kind,
    required String key,
    required bool synced,
  }) async {
    if (setCloudItemError case final err?) {
      throw err;
    }
    if (setCloudItemReturnsFull && synced) {
      calls.add('setCloudItemSynced:$kind:$key:$synced');
      final list = cloudItems[kind] ?? const <CloudItemDto>[];
      final current = list.firstWhere((item) => item.key == key);
      final fullItem = CloudItemDto(
        kind: current.kind,
        key: current.key,
        name: current.name,
        local: current.local,
        cloud: false,
        synced: false,
        size: current.size,
        updatedAt: current.updatedAt,
        hasImage: current.hasImage,
        state: 'full',
      );
      cloudItems[kind] = [
        for (final item in list) item.key == key ? fullItem : item,
      ];
      return fullItem;
    }
    final updated = await super.crateApiCoreSetCloudItemSynced(
      kind: kind,
      key: key,
      synced: synced,
    );
    if (synced && setCloudItemConflictCopy != null) {
      final copy = setCloudItemConflictCopy!;
      setCloudItemConflictCopy = null;
      cloudItems[kind] = [...?cloudItems[kind], copy];
    }
    return updated;
  }
}

AppController _makeController({
  BridgePlatform platform = BridgePlatform.macOs,
  Future<ProcessResult> Function(String, List<String>)? runDesktopOpen,
}) => AppController(
  info: BridgeInfo(
    platform: platform,
    appVersion: '4.0.0-alpha.6',
    userRoot: '/tmp/keytao-test',
  ),
  runDesktopOpen: runDesktopOpen ?? Process.run,
);

Future<void> _pumpApp(
  WidgetTester tester,
  Widget child, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size size = const Size(1200, 900),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: platform,
      scheme: UiColorSchemeDto.light,
      home: child,
    ),
  );
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late _CloudTestCore core;

  setUp(() {
    core = _CloudTestCore();
    RustLib.initMock(api: core);
  });

  tearDown(() async {
    await core.events.close();
    RustLib.dispose();
  });

  test('formatCommaInt and formatCloudSyncTime format values cleanly', () {
    expect(formatCommaInt(0), '0');
    expect(formatCommaInt(500), '500');
    expect(formatCommaInt(3420), '3,420');
    expect(formatCommaInt(100000), '100,000');

    final now = DateTime(2026, 12, 31, 16, 30);
    expect(
      formatCloudSyncTime(DateTime(2026, 12, 31, 15, 20).toIso8601String(), now: now),
      '今天 15:20',
    );
    expect(
      formatCloudSyncTime(DateTime(2026, 12, 30, 21, 4).toIso8601String(), now: now),
      '昨天 21:04',
    );
    expect(
      formatCloudSyncTime(DateTime(2026, 12, 20, 9, 5).toIso8601String(), now: now),
      '12月20日 09:05',
    );
  });

  group('Controller state and sync moments with FakeCore', () {
    test('stored off stays off after refresh and toggles cleanly', () async {
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: false,
        localCount: 3420,
        consent: 'none',
        otherAccount: false,
        syncing: false,
      );
      final c = _makeController();
      addTearDown(c.dispose);

      await c.refreshInputMemoryState();
      expect(c.inputMemoryEnabled, isFalse);
      expect(c.inputMemoryCount, 3420);

      await c.setInputMemoryEnabled(true);
      expect(c.inputMemoryEnabled, isTrue);
      expect(core.calls, contains('setInputMemoryEnabled:true'));

      await c.setInputMemoryEnabled(false);
      expect(c.inputMemoryEnabled, isFalse);
      expect(core.calls, contains('setInputMemoryEnabled:false'));
    });

    test('running sync never sets global busy flag', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'Alice');
      final gate = Completer<InputMemoryStateDto>();
      core.syncInputMemoryGate = gate;
      final c = _makeController()..accountUser = core.sessionUser;
      addTearDown(c.dispose);

      final syncFuture = c.syncAccountCloud();
      await Future<void>.delayed(Duration.zero);
      expect(c.inputMemorySyncing, isTrue);
      expect(c.busy, isFalse);

      gate.complete(
        const InputMemoryStateDto(
          enabled: true,
          localCount: 120,
          cloudCount: 120,
          lastSyncedAt: '2026-12-31T07:20:00Z',
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        ),
      );
      await syncFuture;
      expect(c.inputMemorySyncing, isFalse);
      expect(c.busy, isFalse);
      expect(c.inputMemoryState?.cloudCount, 120);
    });

    test('coordinator runs items -> profile -> memory strictly in order across triggers', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'Alice');
      final c = _makeController();
      addTearDown(c.dispose);
      await c.readStateForTest();

      final itemsGate = Completer<CloudItemsSyncResultDto>();
      final profileGate = Completer<String>();
      final memoryGate = Completer<InputMemoryStateDto>();
      core
        ..syncCloudItemsGate = itemsGate
        ..fetchSchemeProfileGate = profileGate
        ..syncInputMemoryGate = memoryGate
        ..calls.clear();

      final reloadFuture = c.reloadAccountSession();
      await Future<void>.delayed(Duration.zero);

      // Step 1 started; Steps 2 and 3 must not have started yet.
      expect(core.calls, contains('syncCloudItems:false'));
      expect(core.calls, isNot(contains('fetchSchemeProfile')));
      expect(core.calls, isNot(contains('syncInputMemory:false')));

      itemsGate.complete(
        const CloudItemsSyncResultDto(
          items: [],
          themesChanged: false,
          keyboardsChanged: false,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      // Step 2 started; Step 3 must still wait for Step 2.
      expect(core.calls, contains('fetchSchemeProfile'));
      expect(core.calls, isNot(contains('syncInputMemory:false')));

      profileGate.complete(jsonEncode({'profile': null, 'updateAt': null}));
      await Future<void>.delayed(Duration.zero);

      expect(core.calls, contains('syncInputMemory:false'));
      memoryGate.complete(core.inputMemoryState);
      await reloadFuture;

      final itemsIdx = core.calls.indexOf('syncCloudItems:false');
      final profileIdx = core.calls.indexOf('fetchSchemeProfile');
      final memoryIdx = core.calls.indexOf('syncInputMemory:false');
      expect(itemsIdx, lessThan(profileIdx));
      expect(profileIdx, lessThan(memoryIdx));

      // Consent accept triggers a forced coordinated run in the same order.
      core
        ..syncCloudItemsGate = null
        ..fetchSchemeProfileGate = null
        ..syncInputMemoryGate = null
        ..calls.clear();
      await c.answerCloudConsent(true);
      await Future<void>.delayed(Duration.zero);

      final fItemsIdx = core.calls.indexOf('syncCloudItems:true');
      final fProfileIdx = core.calls.indexOf('fetchSchemeProfile');
      final fMemoryIdx = core.calls.indexOf('syncInputMemory:true');
      expect(fItemsIdx, isNonNegative);
      expect(fItemsIdx, lessThan(fProfileIdx));
      expect(fProfileIdx, lessThan(fMemoryIdx));

      // Browser login triggers the same ordered coordinator.
      String? authUrl;
      final browserCtrl = _makeController(
        runDesktopOpen: (_, args) async {
          authUrl = args.last;
          return ProcessResult(0, 0, '', '');
        },
      );
      addTearDown(browserCtrl.dispose);
      await browserCtrl.readStateForTest();
      expect(await browserCtrl.startBrowserAuth(), isTrue);
      final stateParam = Uri.parse(authUrl!).queryParameters['state']!;
      core.calls.clear();
      expect(
        await browserCtrl.completeBrowserAuth(code: 'pkce-code', state: stateParam),
        isTrue,
      );
      await Future<void>.delayed(Duration.zero);

      final bItemsIdx = core.calls.indexOf('syncCloudItems:false');
      final bProfileIdx = core.calls.indexOf('fetchSchemeProfile');
      final bMemoryIdx = core.calls.indexOf('syncInputMemory:false');
      expect(bItemsIdx, isNonNegative);
      expect(bItemsIdx, lessThan(bProfileIdx));
      expect(bProfileIdx, lessThan(bMemoryIdx));
    });

    test('second start while running coalesces into one follow-up run, never two at once', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'Alice');
      final c = _makeController();
      addTearDown(c.dispose);
      await c.readStateForTest();
      c.accountUser = core.sessionUser;

      var activeRuns = 0;
      var maxConcurrent = 0;
      var runCount = 0;
      final firstGate = Completer<CloudItemsSyncResultDto>();
      core.onSyncCloudItems = (force) async {
        activeRuns++;
        if (activeRuns > maxConcurrent) maxConcurrent = activeRuns;
        runCount++;
        try {
          if (runCount == 1) {
            return await firstGate.future;
          }
          return const CloudItemsSyncResultDto(
            items: [],
            themesChanged: false,
            keyboardsChanged: false,
          );
        } finally {
          activeRuns--;
        }
      };
      core.calls.clear();

      final f1 = c.syncAccountCloud();
      await Future<void>.delayed(Duration.zero);
      expect(runCount, 1);

      // Three more starts while run 1 is in flight -> only ONE follow-up run.
      final f2 = c.syncAccountCloud();
      final f3 = c.syncAccountCloud(force: true);
      final f4 = c.syncAccountCloud();
      await Future<void>.delayed(Duration.zero);
      expect(runCount, 1);

      firstGate.complete(
        const CloudItemsSyncResultDto(
          items: [],
          themesChanged: false,
          keyboardsChanged: false,
        ),
      );
      await Future.wait([f1, f2, f3, f4]);

      expect(maxConcurrent, 1);
      expect(runCount, 2);
      expect(
        core.calls.where((call) => call.startsWith('syncCloudItems:')).toList(),
        ['syncCloudItems:false', 'syncCloudItems:true'],
      );
      expect(
        core.calls.where((call) => call.startsWith('syncInputMemory:')).toList(),
        ['syncInputMemory:false', 'syncInputMemory:true'],
      );
    });

    test('account change or sign-out mid-run drops the rest of that run', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'Alice');
      final c = _makeController();
      addTearDown(c.dispose);
      await c.readStateForTest();
      c.accountUser = core.sessionUser;

      final gate = Completer<CloudItemsSyncResultDto>();
      core
        ..syncCloudItemsGate = gate
        ..calls.clear();

      final runFuture = c.syncAccountCloud();
      await Future<void>.delayed(Duration.zero);
      expect(core.calls, ['getCloudUsage', 'syncCloudItems:false']);

      // Sign out while step 1 is still running.
      await c.logout();
      gate.complete(
        CloudItemsSyncResultDto(
          items: [
            CloudItemDto(
              kind: 'theme',
              key: 'stale',
              name: '旧账号主题',
              local: false,
              cloud: true,
              synced: false,
              size: BigInt.from(1024),
              hasImage: false,
              state: 'cloudOnly',
            ),
          ],
          themesChanged: true,
          keyboardsChanged: true,
        ),
      );
      await runFuture;

      expect(core.calls, isNot(contains('fetchSchemeProfile')));
      expect(core.calls, isNot(contains('syncInputMemory:false')));
      expect(c.cloudItemsFor('theme'), isNull);

      // Switching directly to a different account mid-run drops account 1's rest
      // of run and stale items, then runs account 2 cleanly.
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'Alice');
      c.accountUser = core.sessionUser;
      final switchGate = Completer<CloudItemsSyncResultDto>();
      var syncCall = 0;
      core
        ..syncCloudItemsGate = null
        ..onSyncCloudItems = (force) async {
          syncCall++;
          if (syncCall == 1) return switchGate.future;
          return CloudItemsSyncResultDto(
            items: [
              CloudItemDto(
                kind: 'theme',
                key: 'bob-theme',
                name: '新账号主题',
                local: true,
                cloud: true,
                synced: true,
                size: BigInt.from(2048),
                hasImage: false,
                state: 'synced',
              ),
            ],
            themesChanged: false,
            keyboardsChanged: false,
          );
        }
        ..calls.clear();

      final runA = c.syncAccountCloud();
      await Future<void>.delayed(Duration.zero);
      expect(core.calls, ['getCloudUsage', 'syncCloudItems:false']);

      core.sessionUser = const AccountUserDto(id: 2, nickname: 'Bob');
      final reloadB = c.reloadAccountSession();
      await Future<void>.delayed(Duration.zero);

      switchGate.complete(
        CloudItemsSyncResultDto(
          items: [
            CloudItemDto(
              kind: 'theme',
              key: 'alice-stale',
              name: '旧账号残留',
              local: false,
              cloud: true,
              synced: false,
              size: BigInt.from(1024),
              hasImage: false,
              state: 'cloudOnly',
            ),
          ],
          themesChanged: true,
          keyboardsChanged: true,
        ),
      );
      await Future.wait([runA, reloadB]);

      expect(
        core.calls.where((call) => call == 'fetchSchemeProfile'),
        hasLength(1),
      );
      expect(
        core.calls.where((call) => call == 'syncInputMemory:false'),
        hasLength(1),
      );
      expect(c.cloudItemsFor('theme')?.map((i) => i.key), ['bob-theme']);
    });

    test('failing step does not stop subsequent steps in the run', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'Alice');
      final c = _makeController();
      addTearDown(c.dispose);
      await c.readStateForTest();
      c.accountUser = core.sessionUser;

      // Step 1 fails -> Steps 2 and 3 still run.
      core
        ..syncCloudItemsError = StateError('network down')
        ..calls.clear();
      await c.syncAccountCloud();
      expect(core.calls, contains('syncCloudItems:false'));
      expect(core.calls, contains('fetchSchemeProfile'));
      expect(core.calls, contains('syncInputMemory:false'));

      // Step 2 fails -> Step 3 still runs.
      core
        ..syncCloudItemsError = null
        ..fetchSchemeProfileError = StateError('500')
        ..calls.clear();
      await c.syncAccountCloud(force: true);
      expect(core.calls, contains('syncCloudItems:true'));
      expect(core.calls, contains('fetchSchemeProfile'));
      expect(core.calls, contains('syncInputMemory:true'));
    });

    test('old server 404 hides rows with no error across usage, items, and memory', () async {
      core
        ..sessionUser = const AccountUserDto(id: 1, nickname: 'Alice')
        ..cloudUsageError = StateError('HTTP 404: Not Found')
        ..syncCloudItemsError = StateError('HTTP 404: Not Found')
        ..syncInputMemoryError = StateError('HTTP 404: Not Found');
      final c = _makeController()..accountUser = core.sessionUser;
      addTearDown(c.dispose);

      await c.syncAccountCloud(force: true);
      await c.refreshCloudUsage();
      expect(c.cloudUsage, isNull);
      expect(c.cloudUsageUnsupported, isTrue);
      expect(c.accountError, isNull);
      expect(c.schemeSyncError, isNull);
      expect(c.inputMemoryError, isNull);
    });

    test('login clears reminder and runs coordinated sync in order', () async {
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 520,
        consent: 'none',
        otherAccount: false,
        syncing: false,
        reminder: 500,
      );
      final c = _makeController();
      addTearDown(c.dispose);
      await c.readStateForTest();

      await c.refreshInputMemoryState();
      expect(c.inputMemoryReminder, 500);
      core.calls.clear();

      final loggedIn = await c.login('alice', 'secret');
      expect(loggedIn, isTrue);
      await Future<void>.delayed(Duration.zero);

      expect(c.inputMemoryReminder, isNull);
      final itemsIdx = core.calls.indexOf('syncCloudItems:false');
      final profileIdx = core.calls.indexOf('fetchSchemeProfile');
      final memoryIdx = core.calls.indexOf('syncInputMemory:false');
      expect(itemsIdx, isNonNegative);
      expect(itemsIdx, lessThan(profileIdx));
      expect(profileIdx, lessThan(memoryIdx));
      expect(core.calls, contains('getCloudUsage'));
    });

    test('applyCloudProfile wires active_keyboard through applySyncedKeyboard and refreshes keyboards', () async {
      core
        ..sessionUser = const AccountUserDto(id: 1, nickname: 'Alice')
        ..mobileInputSettings = const AndroidImeInputSettingsDto(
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
          swipeThresholdDp: 34.0,
          keySoundEnabled: false,
          keySoundVolume: 100,
          keyHintVisible: true,
          mnemonicHintsEnabled: false,
          flickKeysEnabled: true,
          numberRowEnabled: false,
          candidateFontScale: 1.0,
          doubleSpacePeriodEnabled: false,
          symbolAutoReturn: true,
          phrases: [],
          clipboardHistoryEnabled: true,
          clipboardHistoryLimit: 20,
          clipboardSuggestionEnabled: true,
          clipboardSuggestionTimeoutSec: 30,
          clipboardReturnAfterPaste: true,
          clipboardHideSensitive: true,
          floatingPortraitEnabled: false,
          floatingPortraitScale: 80,
          floatingLandscapeEnabled: false,
          floatingLandscapeScale: 70,
          embeddedComposition: false,
          message: '',
        )
        ..keyboardLibrary = const [
          KeyboardSummaryDto(
            id: 'my.qwerty-1234',
            name: '我的键盘',
            builtIn: false,
            current: true,
            hasMnemonics: false,
            recommendedSchemas: [],
            previewLayoutJson: '{}',
          ),
        ];
      final c = _makeController(platform: BridgePlatform.ios)
        ..accountUser = core.sessionUser
        ..pendingCloudProfile = {
          'version': 1,
          'active_scheme': 'keytao',
          'packages': const <dynamic>[],
          'settings': {
            'android': {
              'active_keyboard': 'my.qwerty-1234#compact',
            },
          },
        };
      addTearDown(c.dispose);

      core.calls.clear();
      await c.applyCloudProfile();

      expect(
        core.calls,
        contains('applySyncedKeyboard:my.qwerty-1234#compact'),
      );
      expect(core.calls, contains('getKeyboardLibrary'));
      expect(c.keyboards.map((k) => k.id), contains('my.qwerty-1234'));
    });

    test('resume triggers cloud sync once when signed in', () async {
      final c = _makeController()
        ..accountUser = const AccountUserDto(id: 1, nickname: 'Alice');
      addTearDown(c.dispose);

      c.onResume();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(
        core.calls.where((call) => call == 'syncCloudItems:false'),
        hasLength(1),
      );
      expect(
        core.calls.where((call) => call == 'syncInputMemory:false'),
        hasLength(1),
      );
      expect(core.calls, contains('getCloudUsage'));
    });

    test('dismissInputMemoryReminder clears reminder via bridge', () async {
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 520,
        consent: 'none',
        otherAccount: false,
        syncing: false,
        reminder: 500,
      );
      final c = _makeController();
      addTearDown(c.dispose);

      await c.refreshInputMemoryState();
      await c.dismissInputMemoryReminder(500);
      expect(core.calls, contains('dismissInputMemoryReminder:500'));
      expect(c.inputMemoryReminder, isNull);
    });
  });

  group('InputMemoryCard and AI page', () {
    testWidgets('shows every card state and clear confirmation text', (
      tester,
    ) async {
      final c = _makeController();
      addTearDown(c.dispose);

      // 1. Signed out, free and enabled without account or plan.
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 3420,
        consent: 'none',
        otherAccount: false,
        syncing: false,
      );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.text('输入记忆词条'), findsOneWidget);
      expect(find.text('3,420 条'), findsOneWidget);
      expect(find.text('记住你打过的词，下次优先推荐'), findsOneWidget);
      expect(find.text('未同步'), findsOneWidget);
      expect(find.text('登录同步'), findsOneWidget);
      expect(
        tester
            .widget<AppSwitch>(find.byKey(const ValueKey('ai-input-memory-switch')))
            .onChanged,
        isNotNull,
      );

      // Signed-out clear confirmation wording.
      await tester.tap(find.byKey(const ValueKey('input-memory-clear-button')));
      await tester.pumpAndSettle();
      expect(find.text('清空输入记忆词条？'), findsOneWidget);
      expect(find.text('本机的 3,420 条会删除。'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // 2. Switch off: number stays, cloud row goes away, no hint text.
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: false,
        localCount: 3420,
        consent: 'none',
        otherAccount: false,
        syncing: false,
      );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.text('3,420 条'), findsOneWidget);
      expect(find.byKey(const ValueKey('input-memory-cloud-row')), findsNothing);
      expect(find.text('未同步'), findsNothing);

      // 3. Signed in & followAccountSync off -> 未开启同步 + 开启.
      c
        ..accountUser = const AccountUserDto(id: 1, nickname: 'Alice')
        ..followAccountSync = false
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.text('未开启同步'), findsOneWidget);
      expect(find.text('开启'), findsOneWidget);

      // 4. Signed in & consent == no -> 未开启同步 + 开启.
      c
        ..followAccountSync = true
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          consent: 'no',
          otherAccount: false,
          syncing: false,
        );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.text('未开启同步'), findsOneWidget);
      expect(find.text('开启'), findsOneWidget);

      // 5. Syncing -> 正在同步.
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 3420,
        consent: 'yes',
        otherAccount: false,
        syncing: true,
      );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.text('正在同步'), findsOneWidget);

      // 6. Error -> short error sentence + 重试.
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 3420,
        consent: 'yes',
        otherAccount: false,
        syncing: false,
        error: '网络暂时不可用，请稍后重试。',
      );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.text('网络暂时不可用，请稍后重试。'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      // 7. Signed in & synced -> 云端已同步 + time + cloud count, signed-in clear wording.
      final now = DateTime.now();
      final todaySync = DateTime(now.year, now.month, now.day, 15, 20);
      c.inputMemoryState = InputMemoryStateDto(
        enabled: true,
        localCount: 3420,
        cloudCount: 3420,
        lastSyncedAt: todaySync.toIso8601String(),
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.text('云端已同步'), findsOneWidget);
      expect(find.text('今天 15:20'), findsOneWidget);
      expect(find.text('3,420 条'), findsNWidgets(2));

      await tester.tap(find.byKey(const ValueKey('input-memory-clear-button')));
      await tester.pumpAndSettle();
      expect(find.text('清空输入记忆词条？'), findsOneWidget);
      expect(
        find.text('本机和云端的 3,420 条都会删除，其他设备也会清空。'),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    });

    testWidgets('wide AI page aligns left and right work columns to equal bottom', (
      tester,
    ) async {
      const channel = MethodChannel('ink.rea.keytao/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      final c = ViewController(BridgePlatform.macOs)
        ..activePage = AppPage.ai
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          consent: 'none',
          otherAccount: false,
          syncing: false,
        );
      addTearDown(c.dispose);

      await _pumpApp(tester, AiPage(controller: c), size: const Size(1200, 1200));

      final memBottom = tester
          .getBottomLeft(find.byKey(const ValueKey('ai-input-memory-card')))
          .dy;
      final workbenchBottom = tester
          .getBottomLeft(find.byType(AiWorkbenchCard))
          .dy;
      expect(memBottom, closeTo(workbenchBottom, 1.0));
    });

    test('search index routes 输入记忆词条 with required aliases and drops old habits entries', () {
      final c = ViewController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      final entries = buildSearchIndex(c);

      expect(entries.where((e) => e.name == '记住输入习惯'), isEmpty);
      expect(entries.where((e) => e.name == '已记住的习惯'), isEmpty);
      final memoryEntry = entries.firstWhere((e) => e.name == '输入记忆词条');
      expect(memoryEntry.path, 'AI 智能服务');

      for (final query in const ['输入习惯', '习惯', '记忆', '联想', '历史词', '云同步']) {
        final groups = filterSearchEntries(
          entries,
          query,
          isPhone: false,
          fromSkin: false,
        );
        final names = [for (final g in groups) for (final e in g.entries) e.name];
        expect(names, contains('输入记忆词条'), reason: 'query "$query" should match');
      }
    });

    testWidgets('InputHabitsGroup is absent from desktop and phone settings', (
      tester,
    ) async {
      final desktop = ViewController(BridgePlatform.macOs);
      addTearDown(desktop.dispose);
      await _pumpApp(
        tester,
        SingleChildScrollView(child: DesktopSettings(controller: desktop)),
      );
      expect(find.text('输入习惯'), findsNothing);
      expect(find.text('记住输入习惯'), findsNothing);

      final phone = ViewController(BridgePlatform.ios);
      addTearDown(phone.dispose);
      await _pumpApp(
        tester,
        InputPage(controller: phone),
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
      );
      expect(find.text('输入习惯'), findsNothing);
      expect(find.text('记住输入习惯'), findsNothing);
    });
  });

  group('账号与同步 quota rows and plan cards', () {
    testWidgets('shows counts, full/over-limit rows, hides upgrade on max, placeholder & 404', (
      tester,
    ) async {
      final c = ViewController(BridgePlatform.macOs)
        ..accountUser = const AccountUserDto(id: 7, nickname: '小王')
        ..followAccountSync = true
        ..cloudPackages = const [] // server count must not come from local list!
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          cloudCount: 3420,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        );
      addTearDown(c.dispose);

      // 1. No numbers yet -> quiet placeholder '—', never '0 / 0'.
      await _pumpApp(
        tester,
        SingleChildScrollView(child: AccountCard(controller: c)),
      );
      expect(find.text('0 / 0'), findsNothing);
      expect(find.text('我的主题'), findsOneWidget);
      expect(find.text('我的键盘'), findsOneWidget);
      expect(find.text('我的方案'), findsOneWidget);

      // 2. Lite plan with full scheme row (10 / 10) and downgrade over-limit (12 / 3).
      c.cloudUsage = const CloudUsageDto(
        tier: 'lite',
        themes: CloudUsageCountDto(used: 12, limit: 3),
        keyboards: CloudUsageCountDto(used: 2, limit: 10),
        schemes: CloudUsageCountDto(used: 10, limit: 10),
      );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: AccountCard(controller: c)),
      );
      expect(find.text('3,420 条'), findsOneWidget);
      expect(find.text('12 / 3', findRichText: true), findsOneWidget);
      expect(find.text('2 / 10', findRichText: true), findsOneWidget);
      expect(find.text('10 / 10', findRichText: true), findsOneWidget);
      expect(find.text('已存满，新加的只留在本机'), findsNWidgets(2));
      expect(find.text('升级'), findsNWidgets(2));

      // 3. Highest plan (max): no '升级' button even when full.
      c.cloudUsage = const CloudUsageDto(
        tier: 'max',
        themes: CloudUsageCountDto(used: 100, limit: 100),
        keyboards: CloudUsageCountDto(used: 2, limit: 100),
        schemes: CloudUsageCountDto(used: 50, limit: 50),
      );
      await _pumpApp(
        tester,
        SingleChildScrollView(child: AccountCard(controller: c)),
      );
      expect(find.text('已存满，新加的只留在本机'), findsNWidgets(2));
      expect(find.text('升级'), findsNothing);

      // 4. Old server (404): hide the three rows with limits, no error.
      c
        ..cloudUsage = null
        ..cloudUsageUnsupported = true;
      await _pumpApp(
        tester,
        SingleChildScrollView(child: AccountCard(controller: c)),
      );
      expect(find.text('输入记忆词条'), findsOneWidget);
      expect(find.text('我的主题'), findsNothing);
      expect(find.text('我的键盘'), findsNothing);
      expect(find.text('我的方案'), findsNothing);
      expect(find.byType(NoticeBanner), findsNothing);
    });

    testWidgets('plan cards show cloudLimits when present and never show memory limit', (
      tester,
    ) async {
      core.aiPlans = [
        {
          'tier': 'lite',
          'billingCycle': 'monthly',
          'name': '轻享版 Lite',
          'priceFen': 990,
          'dailyPredictLimit': 300,
          'monthlyPredictLimit': 6000,
          'dailyTransformLimit': 20,
          'monthlyTransformLimit': 300,
          'cloudLimits': {
            'themes': 10,
            'keyboards': 10,
            'schemes': 10,
            'memoryEntries': 10000,
          },
        },
        {
          'tier': 'pro',
          'billingCycle': 'monthly',
          'name': '专业版 Pro',
          'priceFen': 1990,
          'dailyPredictLimit': 1200,
          'monthlyPredictLimit': 25000,
          'dailyTransformLimit': 80,
          'monthlyTransformLimit': 1200,
        },
      ];
      final c = ViewController(BridgePlatform.macOs)
        ..accountUser = const AccountUserDto(id: 7, nickname: '小王')
        ..aiEntitlement = AiEntitlementState(
          jsonEncode({
            'status': 'NONE',
            'plans': core.aiPlans,
            'channels': {'redeemCode': true},
          }),
        );
      addTearDown(c.dispose);

      await _pumpApp(
        tester,
        Builder(
          builder: (context) => Center(
            child: AppButton(
              'open',
              onPress: () => showAiSubscriptionDialog(context, c),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      expect(find.text('云同步：主题 10 · 键盘 10 · 方案 10'), findsOneWidget);
      expect(find.textContaining('10,000'), findsNothing);
      expect(find.textContaining('10000'), findsNothing);
      expect(find.textContaining('记忆'), findsNothing);
    });
  });

  group('CloudItemsPane (我的主题 / 我的键盘)', () {
    testWidgets('renders all 5 states, unreadable cloudOnly error, confirmations, open refresh on sync and conflict toggle, and empty state', (
      tester,
    ) async {
      final now = DateTime.now();
      final todayTime = DateTime(now.year, now.month, now.day, 15, 20);
      final yesterdayTime = DateTime(now.year, now.month, now.day - 1, 21, 4);
      core.cloudItems['theme'] = [
        CloudItemDto(
          kind: 'theme',
          key: 'night',
          name: '夜航',
          local: true,
          cloud: true,
          synced: true,
          size: BigInt.from(20480),
          updatedAt: todayTime.toIso8601String(),
          hasImage: false,
          state: 'synced',
        ),
        CloudItemDto(
          kind: 'theme',
          key: 'sunset',
          name: '海边黄昏',
          local: true,
          cloud: true,
          synced: true,
          size: BigInt.from(1258291),
          updatedAt: yesterdayTime.toIso8601String(),
          hasImage: true,
          state: 'synced',
        ),
        CloudItemDto(
          kind: 'theme',
          key: 'draft',
          name: '青瓷',
          local: true,
          cloud: true,
          synced: true,
          size: BigInt.from(10240),
          updatedAt: todayTime.toIso8601String(),
          hasImage: false,
          state: 'changed',
        ),
        CloudItemDto(
          kind: 'theme',
          key: 'local',
          name: '素笺',
          local: true,
          cloud: false,
          synced: false,
          size: BigInt.from(8192),
          hasImage: false,
          state: 'off',
        ),
        CloudItemDto(
          kind: 'theme',
          key: 'full-one',
          name: '暮雪',
          local: true,
          cloud: false,
          synced: false,
          size: BigInt.from(8192),
          hasImage: false,
          state: 'full',
        ),
        CloudItemDto(
          kind: 'theme',
          key: 'mint',
          name: '薄荷',
          local: false,
          cloud: true,
          synced: false,
          size: BigInt.from(16384),
          hasImage: false,
          state: 'cloudOnly',
        ),
        CloudItemDto(
          kind: 'theme',
          key: 'future-v4',
          name: '新版主题',
          local: false,
          cloud: true,
          synced: false,
          size: BigInt.from(16384),
          hasImage: false,
          state: 'cloudOnly',
        ),
      ];

      final c = _makeController()
        ..accountUser = const AccountUserDto(id: 1, nickname: 'Alice')
        ..cloudUsage = const CloudUsageDto(
          tier: 'lite',
          themes: CloudUsageCountDto(used: 10, limit: 10),
          keyboards: CloudUsageCountDto(used: 2, limit: 10),
          schemes: CloudUsageCountDto(used: 3, limit: 10),
        );
      addTearDown(c.dispose);

      await _pumpApp(
        tester,
        Builder(
          builder: (context) => Center(
            child: AppButton(
              'open-themes',
              onPress: () => showCloudItemsDialog(context, c, kind: 'theme'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-themes'));
      await tester.pumpAndSettle();

      expect(find.text('我的主题'), findsOneWidget);
      expect(find.text('夜航'), findsOneWidget);
      expect(find.text('已同步 · 今天 15:20'), findsOneWidget);
      expect(find.text('海边黄昏'), findsOneWidget);
      expect(find.text('已同步 · 昨天 21:04 · 含背景图 1.2 MB'), findsOneWidget);
      expect(find.text('等待同步 · 今天 15:20'), findsOneWidget);
      expect(find.text('只在本机'), findsOneWidget);
      expect(find.text('已存满，只在本机'), findsOneWidget);
      expect(find.text('云端有，本机没有'), findsNWidgets(2));
      expect(find.textContaining('两边都改过'), findsNothing);

      // Downloading an unreadable cloudOnly item surfaces core error text and changes nothing.
      final revBeforeErr = c.themeLibraryRevision;
      final skinBeforeErr = c.skinRevision;
      core.downloadCloudItemError = StateError('该主题需要更新版 KeyTao 才能读取');
      await tester.ensureVisible(
        find.byKey(const ValueKey('cloud-item-download-future-v4')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('cloud-item-download-future-v4')),
      );
      await tester.pumpAndSettle();
      expect(find.text('该主题需要更新版 KeyTao 才能读取'), findsOneWidget);
      expect(c.themeLibraryRevision, revBeforeErr);
      expect(c.skinRevision, skinBeforeErr);
      expect(
        find.byKey(const ValueKey('cloud-item-download-future-v4')),
        findsOneWidget,
      );
      core.downloadCloudItemError = null;

      // Sync arriving while sheet is open updates open sheet + theme/keyboard libraries & previews.
      core
        ..themeLibrary = const [
          ThemeSummaryDto(
            id: 'my.synced-theme',
            name: '云端新主题',
            builtIn: false,
            category: 'simple',
            current: true,
            light: ThemePreviewColorsDto(
              background: '#FFFFFF',
              foreground: '#111111',
              accent: '#16A34A',
            ),
            dark: ThemePreviewColorsDto(
              background: '#111111',
              foreground: '#FFFFFF',
              accent: '#16A34A',
            ),
          ),
        ]
        ..themeAdjustments = const ThemeAdjustmentsDto(cornerRadius: 14.0)
        ..keyboardLibrary = const [
          KeyboardSummaryDto(
            id: 'my.synced-kb',
            name: '云端新键盘',
            builtIn: false,
            current: true,
            hasMnemonics: false,
            recommendedSchemas: [],
            previewLayoutJson: '{}',
          ),
        ]
        ..syncCloudItemsResult = CloudItemsSyncResultDto(
          items: [
            ...core.cloudItems['theme']!,
            CloudItemDto(
              kind: 'theme',
              key: 'my.synced-theme',
              name: '云端新主题',
              local: true,
              cloud: true,
              synced: true,
              size: BigInt.from(12288),
              updatedAt: todayTime.toIso8601String(),
              hasImage: false,
              state: 'synced',
            ),
          ],
          themesChanged: true,
          keyboardsChanged: true,
        );
      final revBeforeSync = c.themeLibraryRevision;
      final skinBeforeSync = c.skinRevision;
      await c.syncAccountCloud(force: true);
      await tester.pumpAndSettle();

      expect(find.text('云端新主题'), findsOneWidget);
      expect(c.themeLibraryRevision, greaterThan(revBeforeSync));
      expect(c.skinRevision, greaterThan(skinBeforeSync));
      expect(c.activeThemeId, 'my.synced-theme');
      expect(c.themeAdjustments.cornerRadius, 14.0);
      expect(c.keyboards.map((k) => k.id), contains('my.synced-kb'));
      core.syncCloudItemsResult = null;

      // Toggling sync ON when core resolves a conflict adds moved copy to open sheet & refreshes themes.
      core.setCloudItemConflictCopy = CloudItemDto(
        kind: 'theme',
        key: 'local-abc1234567',
        name: '素笺 2',
        local: true,
        cloud: true,
        synced: true,
        size: BigInt.from(8192),
        updatedAt: todayTime.toIso8601String(),
        hasImage: false,
        state: 'synced',
      );
      final revBeforeToggle = c.themeLibraryRevision;
      final skinBeforeToggle = c.skinRevision;
      await tester.ensureVisible(
        find.byKey(const ValueKey('cloud-item-switch-local')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cloud-item-switch-local')));
      await tester.pumpAndSettle();
      expect(find.text('素笺 2'), findsOneWidget);
      expect(c.themeLibraryRevision, greaterThan(revBeforeToggle));
      expect(c.skinRevision, greaterThan(skinBeforeToggle));

      // Switching off asks confirmation first.
      await tester.ensureVisible(
        find.byKey(const ValueKey('cloud-item-switch-night')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cloud-item-switch-night')));
      await tester.pumpAndSettle();
      expect(find.text('从云端移除「夜航」？'), findsOneWidget);
      expect(find.text('本机的不受影响。'), findsOneWidget);
      await tester.tap(find.text('移除'));
      await tester.pumpAndSettle();
      expect(core.calls, contains('setCloudItemSynced:theme:night:false'));

      // Switching on a full item explains with 升级.
      await tester.ensureVisible(
        find.byKey(const ValueKey('cloud-item-switch-full-one')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cloud-item-switch-full-one')));
      await tester.pumpAndSettle();
      expect(find.text('云端主题已存满'), findsOneWidget);
      expect(find.text('升级'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Deleting cloudOnly item asks confirmation.
      await tester.ensureVisible(
        find.byKey(const ValueKey('cloud-item-delete-mint')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cloud-item-delete-mint')));
      await tester.pumpAndSettle();
      expect(find.text('删除云端的「薄荷」？'), findsOneWidget);
      expect(find.text('删除后无法找回。'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(core.calls, contains('deleteCloudItem:theme:mint'));
      expect(find.text('薄荷'), findsNothing);

      // Empty state for keyboards.
      await tester.tap(find.bySemanticsLabel('关闭').last);
      await tester.pumpAndSettle();
      await _pumpApp(
        tester,
        Builder(
          builder: (context) => Center(
            child: AppButton(
              'open-keyboards',
              onPress: () => showCloudItemsDialog(context, c, kind: 'keyboard'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-keyboards'));
      await tester.pumpAndSettle();
      expect(find.text('还没有自定义键盘。'), findsOneWidget);
    });

    testWidgets('switching on without cloud consent asks first, then syncs the item', (
      tester,
    ) async {
      core.sessionUser = const AccountUserDto(id: 42, nickname: '测试用户');
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 7,
        consent: 'no',
        otherAccount: false,
        syncing: false,
      );
      core.cloudItems['theme'] = [
        CloudItemDto(
          kind: 'theme',
          key: 'mine',
          name: '自设',
          local: true,
          cloud: false,
          synced: false,
          size: BigInt.from(8192),
          hasImage: false,
          state: 'off',
        ),
      ];
      final c = _makeController()
        ..accountUser = core.sessionUser
        ..inputMemoryState = core.inputMemoryState;
      addTearDown(c.dispose);
      await _pumpApp(
        tester,
        Builder(
          builder: (context) => Center(
            child: AppButton(
              'open-themes',
              onPress: () => showCloudItemsDialog(context, c, kind: 'theme'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-themes'));
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('cloud-item-switch-mine'));

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byType(CloudConsentDialog), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('cloud-consent-decline')));
      await tester.pumpAndSettle();
      expect(core.calls.where((call) => call.startsWith('setCloudItem')), isEmpty);
      expect(core.inputMemoryState.consent, 'no');

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cloud-consent-accept')));
      await tester.pumpAndSettle();
      expect(core.inputMemoryState.consent, 'yes');
      expect(core.calls, contains('setCloudItemSynced:theme:mine:true'));
      expect(find.byType(NoticeBanner), findsNothing);
    });
  });

  group('Consent dialog priority and reminder banner in AppShell', () {
    testWidgets('consent dialog waits for onboarding and profile dialog, never stacks two dialogs', (
      tester,
    ) async {
      core.cloudItems['theme'] = [
        for (var i = 0; i < 4; i++)
          CloudItemDto(
            kind: 'theme',
            key: 't$i',
            name: '主题$i',
            local: true,
            cloud: false,
            synced: false,
            size: BigInt.from(1024),
            hasImage: false,
            state: 'off',
          ),
      ];
      core.cloudItems['keyboard'] = [
        for (var i = 0; i < 2; i++)
          CloudItemDto(
            kind: 'keyboard',
            key: 'k$i',
            name: '键盘$i',
            local: true,
            cloud: false,
            synced: false,
            size: BigInt.from(1024),
            hasImage: false,
            state: 'off',
          ),
      ];
      final c = ViewController(BridgePlatform.macOs)
        ..accountUser = const AccountUserDto(id: 9, nickname: '老用户')
        ..pendingCloudProfile = {'active_scheme': 'keytao'}
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          consent: 'ask',
          otherAccount: false,
          syncing: false,
        );
      // Allow real loadCloudItems / answerCloudConsent via FakeCore.
      final real = _makeController()
        ..accountUser = c.accountUser
        ..followAccountSync = true
        ..pendingCloudProfile = {'active_scheme': 'keytao'}
        ..inputMemoryState = c.inputMemoryState;
      addTearDown(c.dispose);
      addTearDown(real.dispose);

      // 1. While onboardingReady is false, neither profile nor consent dialog opens.
      await _pumpApp(
        tester,
        AppShell(controller: real, onboardingReady: false),
      );
      expect(find.text('把这些也同步到云端？'), findsNothing);
      expect(find.text('同步云端账号配置'), findsNothing);

      // 2. When onboarding finishes, profile dialog goes first (not consent!).
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: UiColorSchemeDto.light,
          home: AppShell(controller: real, onboardingReady: true),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('同步云端账号配置'), findsOneWidget);
      expect(find.text('把这些也同步到云端？'), findsNothing);

      // 3. After closing profile dialog, consent dialog appears with counts.
      await tester.tap(find.text('暂不应用'));
      await tester.pumpAndSettle();
      expect(find.text('同步云端账号配置'), findsNothing);
      expect(find.text('把这些也同步到云端？'), findsOneWidget);
      expect(find.text('3,420 条'), findsOneWidget);
      expect(find.text('4 个'), findsOneWidget);
      expect(find.text('2 个'), findsOneWidget);
      expect(find.text('加密保存，只有你自己的账号能取回。'), findsOneWidget);

      // 4. Esc dismissal is no answer: answerCloudConsent is NOT called.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('把这些也同步到云端？'), findsNothing);
      expect(
        core.calls.where((call) => call.startsWith('answerCloudConsent')),
        isEmpty,
      );
    });

    testWidgets('consent dialog does not stack on top of update notes dialog', (
      tester,
    ) async {
      final c = _makeController()
        ..accountUser = const AccountUserDto(id: 9, nickname: '老用户')
        ..followAccountSync = true
        ..appUpdate = const AppUpdateDto(
          hasUpdate: true,
          latestVersion: '4.0.1',
          currentVersion: '4.0.0',
          releaseUrl: 'https://example.invalid',
          notes: '更新说明内容',
        );
      addTearDown(c.dispose);

      await _pumpApp(tester, AppShell(controller: c, onboardingReady: true));

      // Open update notes dialog first.
      unawaited(
        showAppUpdateDialog(
          tester.element(find.byType(AppShell)),
          c,
          c.appUpdate,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('更新说明内容'), findsOneWidget);

      // Now consent arrives while update notes dialog is open -> must NOT stack!
      c
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          consent: 'ask',
          otherAccount: false,
          syncing: false,
        )
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('把这些也同步到云端？'), findsNothing);

      // Close update notes dialog -> consent dialog opens right after!
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(find.text('把这些也同步到云端？'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('cloud-consent-accept')));
      await tester.pumpAndSettle();
      expect(core.calls, contains('answerCloudConsent:true'));
    });

    testWidgets('otherAccount consent dialog asks to merge', (tester) async {
      final c = _makeController()
        ..accountUser = const AccountUserDto(id: 9, nickname: '新账号')
        ..followAccountSync = true
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 800,
          consent: 'ask',
          otherAccount: true,
          syncing: false,
        );
      addTearDown(c.dispose);

      await _pumpApp(tester, AppShell(controller: c, onboardingReady: true));
      await tester.pumpAndSettle();
      expect(find.text('这台设备上的输入记忆属于另一个账号'), findsOneWidget);
      expect(find.text('要合并到当前账号吗？'), findsOneWidget);
      expect(find.text('不合并'), findsOneWidget);
      expect(find.text('合并'), findsOneWidget);

      await tester.tap(find.text('不合并'));
      await tester.pumpAndSettle();
      expect(core.calls, contains('answerCloudConsent:false'));
    });

    testWidgets('reminder banner appears once in shell, dismisses via bridge, and hides on login', (
      tester,
    ) async {
      final c = _makeController()
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 520,
          consent: 'none',
          otherAccount: false,
          syncing: false,
          reminder: 500,
        );
      addTearDown(c.dispose);

      await _pumpApp(tester, AppShell(controller: c, onboardingReady: true));
      expect(
        find.byKey(const ValueKey('input-memory-reminder-banner')),
        findsOneWidget,
      );
      expect(find.text('输入记忆词条已有 500 条，还没有同步'), findsOneWidget);
      expect(find.text('卸载后会丢失，登录账号即可同步保存。'), findsOneWidget);
      expect(find.text('登录同步'), findsOneWidget);

      // Dismiss calls bridge and removes banner.
      await tester.tap(
        find.byKey(const ValueKey('input-memory-reminder-dismiss')),
      );
      await tester.pumpAndSettle();
      expect(core.calls, contains('dismissInputMemoryReminder:500'));
      expect(
        find.byKey(const ValueKey('input-memory-reminder-banner')),
        findsNothing,
      );

      // Re-show reminder, then sign in -> disappears immediately.
      c
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 2100,
          consent: 'none',
          otherAccount: false,
          syncing: false,
          reminder: 2000,
        )
        ..notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('输入记忆词条已有 2,000 条，还没有同步'), findsOneWidget);

      await c.login('alice', 'pw');
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('input-memory-reminder-banner')),
        findsNothing,
      );
    });
  });

  group('Real state: unknown count before first snapshot & clear/off during sync', () {
    test('clear and switch-off while syncInputMemory is running keep their state', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'Alice');
      final c = _makeController()
        ..accountUser = core.sessionUser
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          cloudCount: 3420,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        );
      addTearDown(c.dispose);

      // 1. Clear while sync is in flight: stale sync reply must not restore old count.
      final gate1 = Completer<InputMemoryStateDto>();
      core.syncInputMemoryGate = gate1;
      final sync1 = c.syncAccountCloud();
      await Future<void>.delayed(Duration.zero);
      expect(c.inputMemorySyncing, isTrue);

      await c.clearInputMemory();
      expect(c.inputMemoryCount, 0);

      gate1.complete(
        const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          cloudCount: 3420,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        ),
      );
      await sync1;
      expect(c.inputMemoryCount, 0);

      // 2. Switch off while sync is in flight: stale sync reply must not re-enable.
      final gate2 = Completer<InputMemoryStateDto>();
      core.syncInputMemoryGate = gate2;
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 500,
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      final sync2 = c.syncAccountCloud();
      await Future<void>.delayed(Duration.zero);

      await c.setInputMemoryEnabled(false);
      expect(c.inputMemoryEnabled, isFalse);

      gate2.complete(
        const InputMemoryStateDto(
          enabled: true,
          localCount: 500,
          cloudCount: 500,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        ),
      );
      await sync2;
      expect(c.inputMemoryEnabled, isFalse);
    });

    test('old server HTTP 404 inside InputMemoryStateDto.error stays quiet', () async {
      core
        ..sessionUser = const AccountUserDto(id: 1, nickname: 'Alice')
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 20,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
          error: '获取记忆状态失败 (HTTP 404)',
        );
      final c = _makeController()..accountUser = core.sessionUser;
      addTearDown(c.dispose);

      await c.syncAccountCloud(force: true);
      expect(c.inputMemoryState?.error, isNull);
      expect(c.inputMemoryError, isNull);
    });

    testWidgets('unknown localCount renders card, account row, and consent dialog without invented numbers', (
      tester,
    ) async {
      final c = _makeController()
        ..accountUser = const AccountUserDto(id: 1, nickname: 'Alice')
        ..followAccountSync = true
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: null,
          cloudCount: null,
          lastSyncedAt: null,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        );
      addTearDown(c.dispose);

      await _pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      expect(find.byKey(const ValueKey('input-memory-count')), findsNothing);
      expect(find.text('0 条'), findsNothing);
      expect(find.text('记住你打过的词，下次优先推荐'), findsOneWidget);
      expect(find.text('等待同步'), findsOneWidget);
      expect(find.text('云端已同步'), findsNothing);

      // Clear button stays enabled and confirmation uses wording without invented count.
      await tester.tap(find.byKey(const ValueKey('input-memory-clear-button')));
      await tester.pumpAndSettle();
      expect(find.text('清空输入记忆词条？'), findsOneWidget);
      expect(
        find.text('本机和云端的输入记忆都会删除，其他设备也会清空。'),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // AccountCard row shows quiet '—', never '0 条'.
      await _pumpApp(
        tester,
        SingleChildScrollView(child: AccountCard(controller: c)),
      );
      expect(find.text('0 条'), findsNothing);

      // Consent dialog omits count for memory when unknown.
      await _pumpApp(
        tester,
        Builder(
          builder: (context) => Center(
            child: AppButton(
              'open-consent',
              onPress: () => showCloudConsentDialog(
                context,
                otherAccount: false,
                memoryCount: null,
                themesCount: 3,
                keyboardsCount: 1,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-consent'));
      await tester.pumpAndSettle();
      expect(find.text('输入记忆词条'), findsOneWidget);
      expect(find.text('0 条'), findsNothing);
      expect(find.text('3 个'), findsOneWidget);
      expect(find.text('1 个'), findsOneWidget);
    });
  });
}
