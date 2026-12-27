import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/shell.dart';

import 'controller_parity_test.dart' show FakeAndroid, FakeCore;

class _StartupCore extends FakeCore {
  final migration = Completer<String?>();
  final migrating = Completer<void>();
  bool migrationPending = true;
  int migrationChecks = 0;
  int migrations = 0;

  @override
  Future<OnboardingDto> crateApiCoreOnboarding() async =>
      const OnboardingDto(completed: false);

  @override
  Future<bool> crateApiCorePackageMigrationPending() async {
    migrationChecks++;
    return migrationPending;
  }

  @override
  Future<String?> crateApiCoreMigrateToIsolated({
    required FutureOr<String> Function() androidDeploy,
  }) {
    if (!migrationPending) return Future.value();
    migrations++;
    migrating.complete();
    return migration.future;
  }

  @override
  Future<String?> crateApiCorePendingMigrationBackupDir() async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const placeholder = BridgeInfo(
    platform: BridgePlatform.ios,
    appVersion: 'test',
    userRoot: '',
  );
  for (final platform in [BridgePlatform.macOs, BridgePlatform.ios]) {
    testWidgets(
      '${platform.name} renders the workspace and inline retry before the native bridge',
      (tester) async {
        final bridge = Completer<BridgeInfo>();
        var attempts = 0;
        final c = AppController(
          info: BridgeInfo(
            platform: platform,
            appVersion: 'test',
            userRoot: '',
          ),
          initializeBridge: () {
            attempts++;
            return bridge.future;
          },
        );
        addTearDown(c.dispose);
        await tester.pumpWidget(KeyTaoApp(controller: c));
        final first = c.retryStartup();
        await tester.pump();
        expect(find.byType(AppShell), findsOneWidget);
        expect(find.text('键道正在启动…'), findsNothing);
        expect(c.busy, isTrue);
        expect(c.bridgeReady, isFalse);
        final revision = c.userWordsRevision;
        c.onResume();
        expect(c.userWordsRevision, revision);
        expect(await c.refreshState(), isFalse);
        await c.retryStartup();
        expect(attempts, 1);
        bridge.completeError(StateError('bridge unavailable'));
        await first;
        await tester.pump();
        expect(c.startupError, contains('bridge unavailable'));
        expect(find.text('重试启动', skipOffstage: false), findsOneWidget);
        expect(find.byType(AppShell), findsOneWidget);
        expect(find.byType(OnboardingPage), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  test('Android startup defers workspace migration until storage is writable', () async {
    final root = Directory.systemTemp.createTempSync('keytao-android-startup-');
    addTearDown(() => root.deleteSync(recursive: true));
    final api = _StartupCore()..migrationPending = false;
    final android = FakeAndroid(api.calls)
      ..permission = {'granted': false, 'writable': false};
    RustLib.initMock(api: api);
    final c = AppController(
      info: BridgeInfo(platform: BridgePlatform.android, appVersion: 'test', userRoot: root.path),
      android: android,
    );
    addTearDown(() async {
      c.dispose();
      await api.events.close();
      await android.progress.close();
      RustLib.dispose();
    });

    await c.retryStartup();
    expect(c.initialOnboardingCompleted, isFalse);
    expect(c.migrationError, isNull);
    expect(api.migrationChecks, 0);

    android.permission = {'granted': true, 'writable': true};
    await c.refreshState();
    expect(c.storageReady, isTrue);
    expect(api.migrationChecks, 1);
    await c.refreshState();
    expect(api.migrationChecks, 1);
  });

  test(
    'a retry keeps migration exclusive and reports repair progress and results',
    () async {
      final root = Directory.systemTemp.createTempSync('keytao-startup-');
      addTearDown(() => root.deleteSync(recursive: true));
      final info = BridgeInfo(
        platform: BridgePlatform.ios,
        appVersion: 'test',
        userRoot: root.path,
      );
      final api = _StartupCore();
      RustLib.initMock(api: api);
      var attempts = 0;
      final c = AppController(
        info: placeholder,
        initializeBridge: () async {
          if (++attempts == 1) throw StateError('bridge unavailable');
          return info;
        },
      );
      addTearDown(() async {
        c.dispose();
        await api.events.close();
        RustLib.dispose();
      });
      await c.retryStartup();
      expect(c.startupError, contains('bridge unavailable'));
      final retry = c.retryStartup();
      await api.migrating.future.timeout(const Duration(seconds: 5));
      expect(api.migrations, 1);
      expect(c.startupError, isNull);
      expect(c.startupStatus, contains('迁移'));
      expect(
        await c.run(() => fail('started a conflicting operation')),
        isFalse,
      );
      api.events.add(
        const BridgeEvent(
          kind: BridgeEventKind.deployProgress,
          deployProgress: DeployProgressDto(
            packageKey: 'keytao',
            packageName: '键道6',
            index: 1,
            total: 1,
            step: DeployStepDto.compile,
            queuedPackageKeys: [],
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(c.startupStatus, contains('键道6'));
      api.events.add(
        const BridgeEvent(
          kind: BridgeEventKind.deployProgress,
          deployProgress: DeployProgressDto(
            packageKey: 'keytao',
            packageName: '键道6',
            index: 1,
            total: 1,
            step: DeployStepDto.done,
            queuedPackageKeys: [],
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(c.operationLogs, contains(contains('[DEPLOY] 键道6 部署完成')));
      api.migration.complete('Easy English 自动部署失败：模拟错误');
      await retry.timeout(const Duration(seconds: 5));
      expect(c.startupStatus, isNull);
      expect(
        c.operationLogs.where((line) => line.contains('[MIGRATE]')),
        hasLength(2),
      );
      expect(
        c.operationLogs,
        contains(contains('[DEPLOY ERROR] Easy English 自动部署失败')),
      );
      expect(c.initialOnboardingCompleted, isFalse);
      c.clearOperationLogs();
      api.migrationPending = false;
      await c.startPackageMigration();
      expect(
        c.operationLogs.where((line) => line.contains('[MIGRATE]')),
        isEmpty,
      );
    },
  );
}
