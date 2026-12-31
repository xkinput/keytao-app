import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/cloud_consent_dialog.dart';
import 'package:keytao/src/ui/features/ai/input_memory_card.dart';
import 'package:keytao/src/ui/features/library/account_card.dart';
import 'package:keytao/src/ui/features/library/library_page.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;

class _RepairCore extends FakeCore {
  AccountUserDto? sessionUser;
  bool followAccountSyncState = true;
  Object? syncCloudItemsError;
  Object? syncInputMemoryError;
  Completer<AccountUserDto?>? accountSessionGate;
  Completer<AccountUserDto?>? accountRefreshGate;
  Future<CloudItemsSyncResultDto> Function(bool force)? onSyncCloudItems;
  Future<String> Function()? onFetchSchemeProfile;
  Future<InputMemoryStateDto> Function(bool force)? onSyncInputMemory;
  Future<CloudUsageDto> Function()? onGetCloudUsage;

  @override
  Future<AccountUserDto?> crateApiCoreAccountSession() async {
    calls.add('accountSession');
    if (accountSessionGate case final gate?) return gate.future;
    return sessionUser;
  }

  @override
  Future<AccountUserDto?> crateApiCoreAccountRefresh() async {
    calls.add('accountRefresh');
    if (accountRefreshGate case final gate?) return gate.future;
    return sessionUser;
  }

  @override
  Future<AccountUserDto?> crateApiCoreAccountRefreshProfile() async {
    calls.add('accountRefreshProfile');
    return sessionUser;
  }

  @override
  Future<AccountUserDto> crateApiCoreAccountLogin({
    required String name,
    required String password,
  }) async {
    calls.add('login:$name');
    sessionUser = const AccountUserDto(id: 7, nickname: 'A');
    inputMemoryState = const InputMemoryStateDto(
      enabled: true,
      localCount: 520,
      cloudCount: 520,
      consent: 'yes',
      otherAccount: false,
      syncing: false,
    );
    return sessionUser!;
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
    if (onFetchSchemeProfile case final fn?) return fn();
    return jsonEncode({'profile': null, 'updateAt': null});
  }

  @override
  Future<String> crateApiCoreListCloudPackages() async => '[]';

  @override
  Future<CloudItemsSyncResultDto> crateApiCoreSyncCloudItems({
    required bool force,
  }) async {
    calls.add('syncCloudItems:$force');
    if (onSyncCloudItems case final fn?) return fn(force);
    if (syncCloudItemsError case final err?) throw err;
    return const CloudItemsSyncResultDto(
      items: [],
      themesChanged: false,
      keyboardsChanged: false,
    );
  }

  @override
  Future<CloudUsageDto> crateApiCoreGetCloudUsage() async {
    calls.add('getCloudUsage');
    if (onGetCloudUsage case final fn?) return fn();
    if (cloudUsageError case final err?) throw err;
    return const CloudUsageDto(
      tier: 'free',
      themes: CloudUsageCountDto(used: 1, limit: 3),
      keyboards: CloudUsageCountDto(used: 0, limit: 3),
      schemes: CloudUsageCountDto(used: 1, limit: 3),
    );
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreGetInputMemoryState() async {
    calls.add('getInputMemoryState');
    return inputMemoryState;
  }

  @override
  Future<InputMemoryStateDto> crateApiCoreSyncInputMemory({
    required bool force,
  }) async {
    calls.add('syncInputMemory:$force');
    if (onSyncInputMemory case final fn?) return fn(force);
    if (syncInputMemoryError case final err?) throw err;
    return inputMemoryState;
  }

  @override
  Future<String> crateApiCoreUploadCloudPackage({
    required String schemeKey,
    String? expectedSha256,
  }) async {
    calls.add('uploadCloudPackage:$schemeKey');
    return '{}';
  }

  @override
  Future<void> crateApiCoreDeleteCloudPackage({required String id}) async {
    calls.add('deleteCloudPackage:$id');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _RepairCore core;

  setUp(() {
    core = _RepairCore();
    RustLib.initMock(api: core);
  });

  tearDown(() {
    RustLib.dispose();
  });

  AppController makeController({
    Future<BridgeInfo> Function()? initializeBridge,
  }) => AppController(
    info: const BridgeInfo(
      platform: BridgePlatform.macOs,
      appVersion: '4.0.0-alpha.6',
      userRoot: '/tmp/keytao-repair-test',
    ),
    initializeBridge: initializeBridge,
  );

  Future<void> flush() async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> pumpApp(
    WidgetTester tester,
    Widget child, {
    Size size = const Size(1100, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        scheme: UiColorSchemeDto.light,
        home: Material(child: child),
      ),
    );
    await tester.pump();
  }

  group('M7: AUTH_REQUIRED deep link', () {
    test('signed out opens login dialog instead of AI plans, and login starts sync', () async {
      final c = makeController();
      addTearDown(c.dispose);

      expect(
        c.handleLuaActionUrl('keytao://ime/ai-subscribe?reason=AUTH_REQUIRED'),
        isTrue,
      );
      expect(c.takeAiSubscriptionRequest(), isNull);
      expect(c.takeAccountLoginRequest(), isNotNull);

      core.calls.clear();
      expect(await c.login('alice', 'secret'), isTrue);
      await flush();
      expect(core.calls, contains('syncCloudItems:false'));
      expect(core.calls, contains('syncInputMemory:false'));
    });

    test('signed in opens AI page without any dialog', () async {
      final c = makeController()
        ..accountUser = const AccountUserDto(id: 1, nickname: 'A')
        ..selectPage(AppPage.library);
      addTearDown(c.dispose);

      expect(
        c.handleLuaActionUrl('keytao://ime/ai-subscribe?reason=AUTH_REQUIRED'),
        isTrue,
      );
      expect(c.takeAiSubscriptionRequest(), isNull);
      expect(c.takeAccountLoginRequest(), isNull);
      expect(c.activePage, AppPage.ai);
    });

    test('cold start waits for account load: resolves to AI page when signed in', () async {
      final refreshGate = Completer<AccountUserDto?>();
      core
        ..sessionUser = const AccountUserDto(id: 9, nickname: 'ColdUser')
        ..accountRefreshGate = refreshGate;
      final c = makeController();
      addTearDown(c.dispose);

      final startup = c.retryStartup();
      await flush();
      // Account load is still waiting on accountRefreshGate.
      expect(
        c.handleLuaActionUrl('keytao://ime/ai-subscribe?reason=AUTH_REQUIRED'),
        isTrue,
      );
      expect(c.takeAccountLoginRequest(), isNull);
      expect(c.takeAiSubscriptionRequest(), isNull);
      expect(c.activePage, isNot(AppPage.ai));

      refreshGate.complete(core.sessionUser);
      await startup;
      await flush();

      expect(c.takeAccountLoginRequest(), isNull);
      expect(c.takeAiSubscriptionRequest(), isNull);
      expect(c.activePage, AppPage.ai);
    });

    test('cold start waits for account load: resolves to login when signed out', () async {
      final sessionGate = Completer<AccountUserDto?>();
      core
        ..sessionUser = null
        ..accountSessionGate = sessionGate;
      final c = makeController();
      addTearDown(c.dispose);

      final startup = c.retryStartup();
      await flush();
      expect(
        c.handleLuaActionUrl('keytao://ime/ai-subscribe?reason=AUTH_REQUIRED'),
        isTrue,
      );
      expect(c.takeAccountLoginRequest(), isNull);
      expect(c.takeAiSubscriptionRequest(), isNull);

      sessionGate.complete(null);
      await startup;
      await flush();

      expect(c.takeAiSubscriptionRequest(), isNull);
      expect(c.takeAccountLoginRequest(), isNotNull);
    });

    test('a login link at the cold start waits for the account, too', () async {
      final refreshGate = Completer<AccountUserDto?>();
      core
        ..sessionUser = const AccountUserDto(id: 9, nickname: 'ColdUser')
        ..accountRefreshGate = refreshGate;
      final c = makeController();
      addTearDown(c.dispose);

      final startup = c.retryStartup();
      expect(c.handleLuaActionUrl('keytao://ime/login'), isTrue);
      await flush();
      refreshGate.complete(core.sessionUser);
      await startup;
      await flush();

      expect(c.takeAccountLoginRequest(), isNull);
    });

    test('other ai-subscribe reasons still open the AI plan dialog', () {
      final c = makeController();
      addTearDown(c.dispose);

      expect(
        c.handleLuaActionUrl(
          'keytao://ime/ai-subscribe?reason=DAILY_QUOTA_EXCEEDED',
        ),
        isTrue,
      );
      expect(
        c.takeAiSubscriptionRequest(),
        AiSubscriptionEntryReason.dailyQuotaExceeded,
      );
      expect(c.takeAccountLoginRequest(), isNull);
    });
  });

  group('M5a & M1: cloud-usage rate limit and old-server probe', () {
    test('resume storm within 10 minutes fires 0 extra getCloudUsage calls', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 10,
        cloudCount: 10,
        lastSyncedAt: '2026-12-31T10:00:00Z',
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      final c = makeController();
      addTearDown(c.dispose);
      await c.reloadAccountSession();
      await flush();
      core.calls.clear();

      for (var i = 0; i < 10; i++) {
        c.onResume();
        await flush();
      }
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 0);
    });

    test('refreshCloudUsage honors 10m cooldown, 1m page-open rule, own changes, and changed sync', () async {
      var now = DateTime(2026, 12, 31, 12, 0);
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      final c = makeController()
        ..cloudUsageClock = (() => now)
        ..accountUser = core.sessionUser;
      addTearDown(c.dispose);

      // Initial sync probes cloud-usage once.
      await c.syncAccountCloud();
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      // Within 10 minutes, normal refreshCloudUsage is skipped.
      core.calls.clear();
      now = now.add(const Duration(minutes: 9, seconds: 59));
      await c.refreshCloudUsage();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 0);

      // At 10 minutes, normal refreshCloudUsage runs again.
      now = now.add(const Duration(seconds: 1));
      await c.refreshCloudUsage();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      // Own changes bypass the 10-minute cooldown immediately.
      core.cloudItems['theme'] = [
        CloudItemDto(
          kind: 'theme',
          key: 'sunset',
          name: '海边黄昏',
          local: true,
          cloud: false,
          synced: false,
          size: BigInt.from(1024),
          hasImage: false,
          state: 'off',
        ),
        CloudItemDto(
          kind: 'theme',
          key: 'mint',
          name: '薄荷',
          local: false,
          cloud: true,
          synced: false,
          size: BigInt.from(1024),
          hasImage: false,
          state: 'cloudOnly',
        ),
      ];
      core.calls.clear();
      await c.setCloudItemSynced('theme', 'sunset', true);
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      core.calls.clear();
      await c.downloadCloudItem('theme', 'mint');
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      core.calls.clear();
      await c.deleteCloudItem('theme', 'mint');
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      core.calls.clear();
      await c.uploadCloudPackage('keytao');
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      core.calls.clear();
      await c.deleteCloudPackage('pkg-1');
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      // Sync that changed themes/keyboards bypasses the 10-minute cooldown.
      core.calls.clear();
      core.onSyncCloudItems = (_) async => const CloudItemsSyncResultDto(
        items: [],
        themesChanged: true,
        keyboardsChanged: false,
      );
      await c.syncAccountCloud();
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

      // Page-open rule (1 minute maxAge): <1m skips, >=1m refreshes.
      core.calls.clear();
      now = now.add(const Duration(seconds: 59));
      await c.refreshCloudUsage(maxAge: const Duration(minutes: 1));
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 0);

      now = now.add(const Duration(seconds: 1));
      await c.refreshCloudUsage(maxAge: const Duration(minutes: 1));
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);
    });

    test('old server 404 on cloud-usage probes before syncCloudItems and skips both', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      core.cloudUsageError = StateError('HTTP 404: Not Found');
      core.syncInputMemoryError = StateError('获取记忆状态失败 (HTTP 404)');
      final c = makeController();
      addTearDown(c.dispose);

      await c.reloadAccountSession();
      await flush();
      expect(c.cloudUsageUnsupported, isTrue);
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);
      expect(
        core.calls.where((x) => x.startsWith('syncCloudItems')).length,
        0,
      );
      expect(c.inputMemoryError, isNull);

      core.calls.clear();
      await c.syncAccountCloud();
      await flush();
      expect(core.calls.where((x) => x == 'getCloudUsage').length, 0);
      expect(
        core.calls.where((x) => x.startsWith('syncCloudItems')).length,
        0,
      );
    });

    test('network error on initial cloud-usage probe still runs syncCloudItems as usual', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      core.cloudUsageError = StateError('SocketException: connection refused');
      final c = makeController();
      addTearDown(c.dispose);

      await c.reloadAccountSession();
      await flush();
      expect(c.cloudUsageUnsupported, isFalse);
      final usageIdx = core.calls.indexOf('getCloudUsage');
      final itemsIdx = core.calls.indexOf('syncCloudItems:false');
      expect(usageIdx, isNonNegative);
      expect(itemsIdx, greaterThan(usageIdx));

      // Online again: the numbers do not wait for the ten minutes.
      core
        ..cloudUsageError = null
        ..calls.clear();
      await c.refreshCloudUsage();
      expect(core.calls, ['getCloudUsage']);
      expect(c.cloudUsage, isNotNull);
    });
  });

  group('M5c: core 401 sign-out reloads session once with no loop', () {
    test('401 from cloud items or consent=none clears Dart accountUser immediately', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 10,
        cloudCount: 10,
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      final c = makeController();
      addTearDown(c.dispose);
      await c.reloadAccountSession(checkSchemeProfile: false);
      await flush();

      core.onSyncCloudItems = (_) async {
        core.sessionUser = null;
        throw StateError('请先登录 KeyTao 账号');
      };
      core.onSyncInputMemory = (_) async => const InputMemoryStateDto(
        enabled: true,
        localCount: 10,
        cloudCount: null,
        consent: 'none',
        otherAccount: false,
        syncing: false,
      );

      await c.syncAccountCloud(force: true);
      await flush();
      expect(c.accountUser, isNull);
    });

    test('401 while clearing signs out here as well', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 10,
        cloudCount: 10,
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      final c = makeController();
      addTearDown(c.dispose);
      await c.reloadAccountSession(checkSchemeProfile: false);
      await flush();

      core
        ..sessionUser = null
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 0,
          consent: 'none',
          otherAccount: false,
          syncing: false,
        );
      await c.clearInputMemory();
      await flush();
      expect(c.accountUser, isNull);
    });

    test('consent=none while core still reports same account triggers reload once without loop', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 10,
        cloudCount: 10,
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      final c = makeController();
      addTearDown(c.dispose);
      await c.reloadAccountSession(checkSchemeProfile: false);
      await flush();

      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 10,
        cloudCount: null,
        consent: 'none',
        otherAccount: false,
        syncing: false,
      );
      core.calls.clear();

      await c.syncAccountCloud(force: true);
      await flush();
      await c.syncAccountCloud(force: true);
      await flush();

      expect(core.calls.where((x) => x == 'accountSession').length, 1);
    });
  });

  group('M4a: consent dialog only while followAccountSync is on', () {
    testWidgets('does not ask while followAccountSync is off, asks when turned on', (
      tester,
    ) async {
      core
        ..sessionUser = const AccountUserDto(id: 1, nickname: 'A')
        ..followAccountSyncState = false
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 25,
          consent: 'ask',
          otherAccount: false,
          syncing: false,
        );
      final c = makeController()
        ..accountUser = core.sessionUser
        ..followAccountSync = false
        ..inputMemoryState = core.inputMemoryState;
      addTearDown(c.dispose);

      expect(c.shouldAskCloudConsent, isFalse);
      await pumpApp(tester, AppShell(controller: c, onboardingReady: true));
      await tester.pumpAndSettle();
      expect(find.byType(CloudConsentDialog), findsNothing);

      core.calls.clear();
      expect(await c.setFollowAccountSync(true), isTrue);
      expect(c.shouldAskCloudConsent, isTrue);

      await tester.pumpAndSettle();
      expect(find.byType(CloudConsentDialog), findsOneWidget);
    });
  });

  group('M3b: clear dialog wording matches core cloud-delete rule', () {
    testWidgets('signed in + consent=yes + followAccountSync=false + cloudCount=null still warns cloud deletion', (
      tester,
    ) async {
      final c = makeController()
        ..accountUser = const AccountUserDto(id: 1, nickname: 'A')
        ..followAccountSync = false
        ..inputMemoryState = const InputMemoryStateDto(
          enabled: true,
          localCount: 3420,
          cloudCount: null,
          consent: 'yes',
          otherAccount: false,
          syncing: false,
        );
      addTearDown(c.dispose);

      await pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      await tester.tap(find.byKey(const ValueKey('input-memory-clear-button')));
      await tester.pumpAndSettle();
      expect(
        find.text('本机和云端的 3,420 条都会删除，其他设备也会清空。'),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // Switch enabled=false with consent=yes also warns cloud deletion.
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: false,
        localCount: 3420,
        cloudCount: null,
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      await pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      await tester.tap(find.byKey(const ValueKey('input-memory-clear-button')));
      await tester.pumpAndSettle();
      expect(
        find.text('本机和云端的 3,420 条都会删除，其他设备也会清空。'),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // consent=no with known cloudCount also warns cloud deletion.
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 3420,
        cloudCount: 120,
        consent: 'no',
        otherAccount: false,
        syncing: false,
      );
      await pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      await tester.tap(find.byKey(const ValueKey('input-memory-clear-button')));
      await tester.pumpAndSettle();
      expect(
        find.text('本机和云端的 3,420 条都会删除，其他设备也会清空。'),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      // consent=no with unknown cloudCount only deletes local.
      c.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 3420,
        cloudCount: null,
        consent: 'no',
        otherAccount: false,
        syncing: false,
      );
      await pumpApp(
        tester,
        SingleChildScrollView(child: InputMemoryCard(controller: c)),
      );
      await tester.tap(find.byKey(const ValueKey('input-memory-clear-button')));
      await tester.pumpAndSettle();
      expect(find.text('本机的 3,420 条会删除。'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    });
  });

  group('Small things 1 & 3', () {
    testWidgets('AccountCard uses 今天 15:20 format everywhere', (tester) async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day, 15, 20);
      final c = makeController()
        ..accountUser = const AccountUserDto(id: 1, nickname: 'A')
        ..lastSchemeSyncAt = today.toIso8601String()
        ..cloudPackages = [
          {
            'id': 'pkg-1',
            'schemeKey': 'keytao',
            'name': '键道',
            'version': '1.0.0',
            'size': 2048,
            'createAt': today.toIso8601String(),
          },
        ];
      addTearDown(c.dispose);

      await pumpApp(
        tester,
        SingleChildScrollView(child: AccountCard(controller: c)),
      );
      expect(find.text('上次同步 今天 15:20'), findsOneWidget);
      expect(find.textContaining('今天 15:20'), findsNWidgets(2));
    });

    test('startup runs syncAccountCloud once instead of twice', () async {
      core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
      core.inputMemoryState = const InputMemoryStateDto(
        enabled: true,
        localCount: 10,
        cloudCount: 10,
        consent: 'yes',
        otherAccount: false,
        syncing: false,
      );
      final c = makeController();
      addTearDown(c.dispose);

      await c.retryStartup();
      await flush();
      // Give deferred startup steps time to complete too.
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(
        core.calls.where((x) => x.startsWith('syncCloudItems:')).length,
        1,
      );
      expect(
        core.calls.where((x) => x.startsWith('syncInputMemory:')).length,
        1,
      );
    });
  });

  testWidgets('LibraryPage refreshCloudUsage runs on open and respects 1-minute rule', (
    tester,
  ) async {
    var now = DateTime(2026, 12, 31, 12, 0);
    core.sessionUser = const AccountUserDto(id: 1, nickname: 'A');
    final c = makeController()
      ..cloudUsageClock = (() => now)
      ..accountUser = core.sessionUser
      ..selectPage(AppPage.library);
    addTearDown(c.dispose);

    await pumpApp(tester, LibraryPage(controller: c));
    await tester.pump();
    expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

    // Leave and return within 1 minute -> no extra call.
    c.selectPage(AppPage.ai);
    await tester.pump();
    now = now.add(const Duration(seconds: 30));
    c.selectPage(AppPage.library);
    await tester.pump();
    expect(core.calls.where((x) => x == 'getCloudUsage').length, 1);

    // Leave and return after 1 minute -> refreshes cloud usage.
    c.selectPage(AppPage.ai);
    await tester.pump();
    now = now.add(const Duration(seconds: 31));
    c.selectPage(AppPage.library);
    await tester.pump();
    expect(core.calls.where((x) => x == 'getCloudUsage').length, 2);
  });
}
