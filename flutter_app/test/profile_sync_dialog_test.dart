import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/android_host.dart';
import 'package:keytao/src/rust/api/core.dart' show LuaActionDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/shell.dart' show AppShell;
import 'package:keytao/src/ui/shell_frame.dart'
    show LeaveGuard, closeSubPages, goToPage, mayCloseWindow, openSubPage;

import 'scheme_sync_test.dart' show AccountCloud, SyncAndroidHost, SyncCore;

final _previewTheme =
    (jsonDecode(
          File('test/fixtures/candidate_panel_themes.json').readAsStringSync(),
        )
        as Map<String, dynamic>)['light'];

class _DialogSyncCore extends SyncCore {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    final method = invocation.memberName.toString();
    if (method.contains('ResolveCandidatePanelPreview')) {
      return jsonEncode(_previewTheme);
    }
    if (method.contains('GetAiEntitlement')) {
      return Future<String>.value('{"entitlement":null}');
    }
    if (method.contains('ListUserWords')) {
      return Future<List<UserWordDto>>.value(const []);
    }
    if (method.contains('PollPendingLuaAction')) {
      return Future<LuaActionDto?>.value(null);
    }
    return super.noSuchMethod(invocation);
  }
}

Future<({AppController controller, _DialogSyncCore api, AccountCloud cloud})>
_mountWithOffer(
  WidgetTester tester, {
  required BridgePlatform platform,
  required Size size,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);

  final cloud = AccountCloud();
  final api = _DialogSyncCore()
    ..enabled = true
    ..exportFromSavedSettings = true
    ..androidInput = platform == BridgePlatform.android
        ? SyncCore.defaultAndroidInput
        : null
    ..cloudsByAccount[1] = cloud
    ..knownThemes = {'keytao.blank', 'keytao.peach'};
  api.sync.accountId = 1;
  cloud.put({
    'version': 1,
    'active_scheme': 'keytao',
    'packages': <dynamic>[],
    'settings': {
      'selected_scheme': 'keytao',
      'ime_ui': {
        'theme_id': 'keytao.peach',
        'color_scheme': 'dark',
        'theme_adjustments': <String, dynamic>{},
      },
    },
  });

  RustLib.initMock(api: api);
  addTearDown(RustLib.dispose);

  final controller = AppController(
    info: BridgeInfo(
      platform: platform,
      appVersion: 'test',
      userRoot: '/local/rime',
    ),
    android: platform == BridgePlatform.android
        ? SyncAndroidHost()
        : const AndroidHost(),
  );
  addTearDown(controller.dispose);

  await controller.readStateForTest();
  controller.error = null;
  await controller.loadSchemeSyncState();
  await controller.reloadAccountSession();
  expect(controller.pendingCloudProfile, isNotNull);

  await tester.pumpWidget(
    KeyTaoApp(
      controller: controller,
      initialOnboarding: const OnboardingDto(completed: true),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  expect(find.text('同步云端账号配置'), findsOneWidget);
  expect(find.text('下载并应用'), findsOneWidget);
  expect(find.text('暂不应用'), findsOneWidget);
  return (controller: controller, api: api, cloud: cloud);
}

final _formFactors = [
  (
    name: 'phone',
    platform: BridgePlatform.android,
    target: TargetPlatform.android,
    size: const Size(390, 800),
  ),
  (
    name: 'desktop',
    platform: BridgePlatform.macOs,
    target: TargetPlatform.macOS,
    size: const Size(1000, 800),
  ),
];

void main() {
  for (final ff in _formFactors) {
    final variant = TargetPlatformVariant.only(ff.target);

    testWidgets(
      '${ff.name}: running state shows live-region progress, blocks controls and every dismissal, waits for keytao:// link, closes with 0 uploads',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          final env = await _mountWithOffer(
            tester,
            platform: ff.platform,
            size: ff.size,
          );
          final uploadsBefore = env.cloud.uploads;

          final applyStarted = Completer<void>();
          final applyRelease = Completer<void>();
          env.api
            ..applyStarted = applyStarted
            ..applyRelease = applyRelease;

          await tester.tap(find.text('下载并应用'));
          await tester.pump();
          await applyStarted.future;
          await tester.pump();

          // Same title, progress sign with live region, no buttons.
          expect(find.text('同步云端账号配置'), findsOneWidget);
          expect(find.byType(AppProgress), findsOneWidget);
          expect(find.text('正在应用…'), findsOneWidget);
          expect(
            find.descendant(
              of: find.byType(DialogPane),
              matching: find.byType(AppButton),
            ),
            findsNothing,
          );
          final liveNode = tester.getSemantics(find.bySemanticsLabel('正在应用…'));
          expect(liveNode.flagsCollection.isLiveRegion, isTrue);

          // Underlying controls (nav tabs, scheme cards/filters) are unreachable.
          expect(
            find.byKey(const ValueKey('nav-skin')).hitTestable(),
            findsNothing,
          );
          final skinNavCenter = tester.getCenter(
            find.byKey(const ValueKey('nav-skin')),
          );
          await tester.tapAt(skinNavCenter);
          await tester.pump();
          expect(env.controller.activePage, AppPage.input);

          // 1. Barrier tap blocked.
          await tester.tapAt(const Offset(10, 10));
          await tester.pump();
          expect(find.text('正在应用…'), findsOneWidget);

          // 2. Downward drag blocked (phone bottom sheet).
          if (ff.platform == BridgePlatform.android) {
            await tester.drag(
              find.text('同步云端账号配置'),
              const Offset(0, 320),
              warnIfMissed: false,
            );
            await tester.pump(const Duration(milliseconds: 200));
            expect(find.text('正在应用…'), findsOneWidget);
          }

          // 3. Escape key blocked.
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pump();
          expect(find.text('正在应用…'), findsOneWidget);

          // 4. Android / system back blocked.
          await tester.binding.handlePopRoute();
          await tester.pump();
          expect(find.text('正在应用…'), findsOneWidget);

          // 5. Search shortcut (Cmd+K / Ctrl+K) blocked.
          final mod = ff.platform == BridgePlatform.macOs
              ? LogicalKeyboardKey.metaLeft
              : LogicalKeyboardKey.controlLeft;
          await tester.sendKeyDownEvent(mod);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(mod);
          await tester.pump();
          expect(find.text('正在应用…'), findsOneWidget);
          expect(find.byType(DialogPane), findsOneWidget);

          // 6. Page switch shortcut & menu action blocked.
          await tester.sendKeyDownEvent(mod);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.digit2);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.digit2);
          await tester.sendKeyUpEvent(mod);
          await tester.pump();
          await goToPage(env.controller, AppPage.skin);
          await tester.pump();
          expect(env.controller.activePage, AppPage.input);
          expect(find.text('正在应用…'), findsOneWidget);

          // 7. Second dialogs blocked while applying (not dropped).
          env.controller.requestAiSubscription();
          env.controller.error = 'should not open error dialog';
          await tester.pump();
          expect(find.text('操作失败'), findsNothing);
          expect(find.byType(DialogPane), findsOneWidget);

          // 8. Arriving keytao:// link waits and is followed afterwards, not dropped.
          expect(env.controller.handleLuaActionUrl('keytao://ime/ai'), isTrue);
          await tester.pump();
          expect(env.controller.activePage, AppPage.input);
          expect(find.text('正在应用…'), findsOneWidget);

          // Complete apply: dialog closes by itself, 0 uploads, queued link runs.
          env.controller.error = null;
          applyRelease.complete();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.pump(const Duration(seconds: 2));

          expect(find.text('同步云端账号配置'), findsNothing);
          expect(env.controller.pendingCloudProfile, isNull);
          expect(env.controller.activePage, AppPage.ai);
          expect(env.cloud.uploads, uploadsBefore);
          expect(env.api.sync.profileDirty, isFalse);
        } finally {
          semantics.dispose();
        }
      },
      variant: variant,
    );

    testWidgets(
      '${ff.name}: failed apply shows NoticeBanner with 重试 & 暂不应用, 0 uploads, retry succeeds with 0 uploads',
      (tester) async {
        final env = await _mountWithOffer(
          tester,
          platform: ff.platform,
          size: ff.size,
        );
        final uploadsBefore = env.cloud.uploads;

        env.api
          ..failNextApply = true
          ..nextApplyError = '云端配置下载失败：网络超时';

        await tester.tap(find.text('下载并应用'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Same title, NoticeBanner error, 重试 + 暂不应用, no second error dialog.
        expect(find.text('同步云端账号配置'), findsOneWidget);
        expect(find.byType(NoticeBanner), findsOneWidget);
        expect(find.text('云端配置下载失败：网络超时'), findsOneWidget);
        expect(find.text('重试'), findsOneWidget);
        expect(find.text('暂不应用'), findsOneWidget);
        expect(find.text('操作失败'), findsNothing);
        expect(env.controller.pendingCloudProfile, isNotNull);

        // Wait past debounce: 0 uploads after failure, not dismissed!
        await tester.pump(const Duration(seconds: 2));
        expect(env.cloud.uploads, uploadsBefore);
        expect(env.api.sync.profileDirty, isFalse);

        // Closing by barrier / Escape / back still blocked in failed state.
        await tester.tapAt(const Offset(10, 10));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(find.text('重试'), findsOneWidget);
        expect(env.cloud.uploads, uploadsBefore);

        // Tap 重试: returns to running state, then succeeds and closes with 0 uploads.
        final retryStarted = Completer<void>();
        final retryRelease = Completer<void>();
        env.api
          ..applyStarted = retryStarted
          ..applyRelease = retryRelease;

        await tester.tap(find.text('重试'));
        await tester.pump();
        await retryStarted.future;
        await tester.pump();
        expect(find.text('正在应用…'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(DialogPane),
            matching: find.byType(AppButton),
          ),
          findsNothing,
        );

        retryRelease.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(seconds: 2));

        expect(find.text('同步云端账号配置'), findsNothing);
        expect(env.controller.pendingCloudProfile, isNull);
        expect(env.cloud.uploads, uploadsBefore);
        expect(env.api.sync.profileDirty, isFalse);
      },
      variant: variant,
    );

    testWidgets(
      '${ff.name}: tapping 暂不应用 after failure refuses offer without uploading',
      (tester) async {
        final env = await _mountWithOffer(
          tester,
          platform: ff.platform,
          size: ff.size,
        );
        final uploadsBefore = env.cloud.uploads;

        env.api
          ..failNextApply = true
          ..nextApplyError = '服务器暂不可用';

        await tester.tap(find.text('下载并应用'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('服务器暂不可用'), findsOneWidget);
        expect(env.cloud.uploads, uploadsBefore);

        await tester.tap(find.text('暂不应用'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('同步云端账号配置'), findsNothing);
        expect(env.controller.pendingCloudProfile, isNull);

        await tester.pump(const Duration(seconds: 2));
        await tester.pump();
        expect(env.cloud.uploads, uploadsBefore);
        expect(env.api.sync.lastCloudProfile, isNotNull);
        expect(env.api.sync.profileDirty, isFalse);
      },
      variant: variant,
    );

    testWidgets(
      '${ff.name}: 401 session expiry during apply closes dialog with 0 uploads and logged-out state',
      (tester) async {
        final env = await _mountWithOffer(
          tester,
          platform: ff.platform,
          size: ff.size,
        );
        final uploadsBefore = env.cloud.uploads;

        env.api
          ..failNextApply = true
          ..clearSessionOnNextApplyFailure = true
          ..nextApplyError = '登录已过期，请先登录';

        await tester.tap(find.text('下载并应用'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(seconds: 2));

        expect(env.controller.error, isNull);
        expect(find.text('同步云端账号配置'), findsNothing);
        expect(find.text('重试'), findsNothing);
        expect(find.text('操作失败'), findsNothing);
        expect(env.controller.accountUser, isNull);
        expect(env.cloud.uploads, uploadsBefore);
        expect(env.api.sync.profileDirty, isFalse);
      },
      variant: variant,
    );

    testWidgets(
      '${ff.name}: external logout during apply closes dialog with 0 uploads',
      (tester) async {
        final env = await _mountWithOffer(
          tester,
          platform: ff.platform,
          size: ff.size,
        );
        final uploadsBefore = env.cloud.uploads;

        final applyStarted = Completer<void>();
        final applyRelease = Completer<void>();
        env.api
          ..applyStarted = applyStarted
          ..applyRelease = applyRelease;

        await tester.tap(find.text('下载并应用'));
        await tester.pump();
        await applyStarted.future;
        await tester.pump();
        expect(find.text('正在应用…'), findsOneWidget);

        await env.controller.logout();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('同步云端账号配置'), findsNothing);
        expect(env.controller.accountUser, isNull);

        applyRelease.complete();
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        expect(env.cloud.uploads, uploadsBefore);
        expect(env.api.sync.profileDirty, isFalse);
      },
      variant: variant,
    );

    testWidgets(
      '${ff.name}: account switch during apply closes dialog with 0 uploads to new account',
      (tester) async {
        final env = await _mountWithOffer(
          tester,
          platform: ff.platform,
          size: ff.size,
        );
        final cloudB = AccountCloud();
        env.api.cloudsByAccount[2] = cloudB;

        final applyStarted = Completer<void>();
        final applyRelease = Completer<void>();
        env.api
          ..applyStarted = applyStarted
          ..applyRelease = applyRelease;

        await tester.tap(find.text('下载并应用'));
        await tester.pump();
        await applyStarted.future;
        await tester.pump();
        expect(find.text('正在应用…'), findsOneWidget);

        env.api.sync.switchAccount(2);
        await env.controller.reloadAccountSession(checkSchemeProfile: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('同步云端账号配置'), findsNothing);
        expect(env.controller.accountUser?.id, 2);

        applyRelease.complete();
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        expect(cloudB.uploads, 0);
        expect(env.api.sync.profileDirty, isFalse);
      },
      variant: variant,
    );
  }

  testWidgets(
    'windows: Ctrl+K search and Ctrl+2 page switch shortcuts blocked while applying',
    (tester) async {
      assert(defaultTargetPlatform == TargetPlatform.windows);
      final env = await _mountWithOffer(
        tester,
        platform: BridgePlatform.windows,
        size: const Size(1000, 800),
      );
      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      env.api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;

      await tester.tap(find.text('下载并应用'));
      await tester.pump();
      await applyStarted.future;
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.byType(DialogPane), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(env.controller.activePage, AppPage.input);
      expect(find.text('正在应用…'), findsOneWidget);

      applyRelease.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets(
    'A1-1: dirty sub-page beneath dialog cannot open LeaveGuard while applying; own route closes even under top overlay; clean close re-asks on next start',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final cloud = AccountCloud();
      final api = _DialogSyncCore()
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      addTearDown(controller.dispose);
      await controller.readStateForTest();
      controller.error = null;
      await controller.loadSchemeSyncState();

      await tester.pumpWidget(
        KeyTaoApp(
          controller: controller,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pump();

      // Open a dirty sub-page BEFORE the cloud offer arrives.
      var leaveAsked = 0;
      final shellContext = tester.element(find.byType(AppShell));
      unawaited(
        openSubPage(
          shellContext,
          controller,
          (_) => LeaveGuard(
            dirty: () => true,
            ask: () async {
              leaveAsked++;
              return true;
            },
            child: const Text('dirty-subpage'),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('dirty-subpage'), findsOneWidget);

      await controller.reloadAccountSession();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsOneWidget);

      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;
      await tester.tap(find.text('下载并应用'));
      await tester.pump();
      await applyStarted.future;
      await tester.pump();
      expect(find.text('正在应用…'), findsOneWidget);

      // closeSubPages / goToPage / mayCloseWindow (with dirty sub-page) refuse immediately.
      expect(await closeSubPages(controller), isFalse);
      expect(await goToPage(controller, AppPage.skin), isFalse);
      expect(await mayCloseWindow(controller), isFalse);
      expect(leaveAsked, 0);
      expect(find.text('dirty-subpage', skipOffstage: false), findsOneWidget);

      // Even if a foreign route is pushed above _CloudProfileDialog, finishing apply
      // removes only _CloudProfileDialog's own route (never pops the top route).
      unawaited(
        showAppDialog<void>(
          shellContext,
          builder: (_) => const DialogPane(
            title: 'foreign-top-overlay',
            child: SizedBox.shrink(),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('foreign-top-overlay'), findsOneWidget);

      applyRelease.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('正在应用…'), findsNothing);
      expect(find.text('同步云端账号配置'), findsNothing);
      expect(find.text('foreign-top-overlay'), findsOneWidget);
      expect(controller.cloudProfileBlocking, isFalse);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'A1-1c: closing window without unsaved work is allowed while applying and next start asks again',
    (tester) async {
      final env = await _mountWithOffer(
        tester,
        platform: BridgePlatform.macOs,
        size: const Size(1000, 800),
      );
      final settingsStarted = Completer<void>();
      final settingsRelease = Completer<void>();
      env.api
        ..applySettingsStarted = settingsStarted
        ..applySettingsRelease = settingsRelease;

      await tester.tap(find.text('下载并应用'));
      await tester.pump();
      await settingsStarted.future;
      await tester.pump();
      expect(find.text('正在应用…'), findsOneWidget);

      // Window close without unsaved sub-pages is allowed mid-apply.
      expect(await mayCloseWindow(env.controller), isTrue);
      // App quits mid-Step b: Step a already saved pending_apply, Step c has not committed yet.
      expect(env.api.sync.lastSyncAt, isNull);
      expect(env.api.sync.lastCloudProfile, isNull);
      expect(env.api.sync.pendingApply, isNotNull);

      // Amendment 5: restarting reconciles pending_apply without repeating the apply;
      // since Step b had not written the cloud settings yet, the dialog asks again.
      env.api.activeTheme = 'keytao.blank';
      env.api.colorScheme = UiColorSchemeDto.auto;
      final nextController = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      addTearDown(nextController.dispose);
      await nextController.readStateForTest();
      await nextController.loadSchemeSyncState();
      await nextController.reloadAccountSession();
      expect(nextController.pendingCloudProfile, isNotNull);
      expect(env.api.sync.pendingApply, isNull);
      expect(env.api.sync.profileDirty, isFalse);

      settingsRelease.complete();
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'A1-2: account_changed from applySchemeProfile never loops (logout drops, same account shows retry)',
    (tester) async {
      // Subcase 1: background 401 clears core account before Dart knows -> dialog closes, no loop.
      final env = await _mountWithOffer(
        tester,
        platform: BridgePlatform.macOs,
        size: const Size(1000, 800),
      );
      final applyStarted = Completer<void>();
      final applyRelease = Completer<void>();
      env.api
        ..applyStarted = applyStarted
        ..applyRelease = applyRelease;

      await tester.tap(find.text('下载并应用'));
      await tester.pump();
      await applyStarted.future;
      await tester.pump();

      // Core loses session in background WITHOUT Dart calling reloadAccountSession first.
      env.api.sync.switchAccount(null);
      applyRelease.complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsNothing);
      expect(env.controller.pendingCloudProfile, isNull);
      expect(env.controller.accountUser, isNull);

      // Pump another frame to verify the dialog does NOT re-open in a loop.
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsNothing);

      // Subcase 2: applySchemeProfile reports account_changed while core is still same account
      // -> error state with 重试 (no loop), then retry succeeds.
      env.cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.blank',
            'color_scheme': 'light',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      env.api.sync.switchAccount(1);
      await env.controller.reloadAccountSession();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('下载并应用'), findsOneWidget);

      env.api.forceNextApplyAccountChanged = true;
      await tester.tap(find.text('下载并应用'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('暂不应用'), findsOneWidget);
      expect(env.controller.pendingCloudProfile, isNotNull);

      await tester.tap(find.text('重试'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsNothing);
      expect(env.controller.pendingCloudProfile, isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'A1-3a & A1-3c & FI-5 & FI-8: onboarding gates dialog, sync off closes it, dispose clears blocking, Lua link waits',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1000, 800);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final cloud = AccountCloud();
      final api = _DialogSyncCore()
        ..enabled = true
        ..exportFromSavedSettings = true
        ..cloudsByAccount[1] = cloud
        ..knownThemes = {'keytao.blank', 'keytao.peach'};
      api.sync.accountId = 1;
      cloud.put({
        'version': 1,
        'active_scheme': 'keytao',
        'packages': <dynamic>[],
        'settings': {
          'selected_scheme': 'keytao',
          'ime_ui': {
            'theme_id': 'keytao.peach',
            'color_scheme': 'dark',
            'theme_adjustments': <String, dynamic>{},
          },
        },
      });
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);

      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/local/rime',
        ),
      );
      addTearDown(controller.dispose);
      await controller.readStateForTest();
      controller.error = null;
      await controller.loadSchemeSyncState();
      await controller.reloadAccountSession();
      expect(controller.pendingCloudProfile, isNotNull);

      // A1-3a: while onboardingReady is false, dialog must NOT open.
      await tester.pumpWidget(
        KeyTaoApp(
          key: const ValueKey('onboarding-not-ready'),
          controller: controller,
          initialOnboarding: const OnboardingDto(completed: false),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsNothing);
      expect(controller.cloudProfileBlocking, isFalse);

      // Once onboarding is ready, dialog opens.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pumpWidget(
        KeyTaoApp(
          key: const ValueKey('onboarding-ready'),
          controller: controller,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsOneWidget);
      expect(controller.cloudProfileBlocking, isTrue);

      // FI-8: keytao://ime/add-word waits while cloudProfileBlocking is true;
      // _AppActionPresenter must not consume it until blocking ends.
      api.calls.clear();
      expect(
        controller.handleLuaActionUrl('keytao://ime/add-word?word=test&code=ab'),
        isTrue,
      );
      await tester.pump();
      expect(controller.hasPendingLuaAction, isFalse);
      expect(controller.takePendingLuaAction(), isNull);
      expect(api.calls.where((c) => c.contains('IsolatedPackages')), isEmpty);

      // A1-3c: switching sync off drops the offer and closes the dialog.
      expect(await controller.setFollowAccountSync(false), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsNothing);
      expect(controller.pendingCloudProfile, isNull);
      expect(controller.cloudProfileBlocking, isFalse);

      // Now that cloudProfileBlocking is false, _AppActionPresenter consumes the queued Lua action once.
      expect(
        api.calls.where((c) => c.contains('IsolatedPackages')),
        hasLength(1),
      );
      expect(controller.hasPendingLuaAction, isFalse);

      // FI-5: disposing AppShell while dialog is open resets cloudProfileBlocking to false.
      expect(await controller.setFollowAccountSync(true), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('同步云端账号配置'), findsOneWidget);
      expect(controller.cloudProfileBlocking, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(controller.cloudProfileBlocking, isFalse);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
