import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/bootstrap.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/ios_host.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';

import 'controller_parity_test.dart'
    show FakeCore, installedLocal, deployedLocal, result, settle;
import 'view_fixture.dart';

class PlatformCore extends FakeCore {
  PlatformCore(this.mobileSettings);
  AndroidImeInputSettingsDto mobileSettings;
  KeyboardSummaryDto? selectedKeyboard;
  final args = <List<String>>[];
  int? pending;
  bool failDeploy = false;
  bool failSearch = false;
  bool failLocal = false;
  bool failStart = false;
  WindowsImeStatusDto windows = windowsStatus();
  Completer<void>? registrationGate;

  @override
  Future<LocalSchemaDto> crateApiCoreCheckLocalSchema() async {
    if (failLocal) throw StateError('offline local check');
    return local;
  }

  @override
  Future<void> crateApiCoreHandleAppArgs({required List<String> args}) async {
    this.args.add(args);
    if (args.contains('keytao://ime/redeploy')) pending ??= 7;
    if (args.any(
      (arg) => arg == 'keytao://ime/redeploy' || arg == 'keytao://ime/open',
    )) {
      events.add(const BridgeEvent(kind: BridgeEventKind.windowsImeAction));
    }
  }

  @override
  Future<WindowsImeStatusDto> crateApiCoreWindowsImeEnsureRegistered() async {
    calls.add('register');
    await registrationGate?.future;
    return windows;
  }

  @override
  Future<void> crateApiCoreWindowsPrepareSearchSchemas() async {
    calls.add('search');
    if (failSearch) throw StateError('offline search');
  }

  @override
  Future<WindowsImeStatusDto> crateApiCoreWindowsImeStatus() async {
    calls.add('windowsStatus');
    return windows;
  }

  @override
  Future<int?> crateApiCoreWindowsPendingImeAction() async {
    calls.add('pending');
    return pending;
  }

  @override
  Future<void> crateApiCoreWindowsDismissImeAction({required int id}) async {
    calls.add('dismiss:$id');
    if (pending == id) pending = null;
  }

  @override
  Future<DeployResultDto> crateApiCoreWindowsRedeployImeAction({
    required int id,
  }) async {
    calls.add('redeploy:$id');
    pending = null;
    if (failDeploy) throw StateError('offline redeploy');
    return crateApiCoreDeployDefault();
  }

  @override
  Future<LinuxImeStatusDto> crateApiCoreLinuxStartIme() async {
    calls.add('linuxStart');
    if (failStart) throw StateError('offline Linux start');
    return linuxStatus;
  }

  @override
  Future<LinuxImeStatusDto> crateApiCoreLinuxImeStatus() async {
    calls.add('linuxStatus');
    return linuxStatus;
  }

  @override
  Future<AndroidImeInputSettingsDto>
  crateApiCoreGetAndroidImeInputSettings() async {
    calls.add('mobileSettings');
    return mobileSettings;
  }

  @override
  Future<MobileKeySoundSettingsDto>
  crateApiCoreGetMobileKeySoundSettings() async =>
      const MobileKeySoundSettingsDto(
        enabled: true,
        volume: 100,
        profile: 'system',
        library_: [],
        soundsDir: '/tmp/key-sounds',
        message: '',
      );

  @override
  Future<AndroidImeInputSettingsDto> crateApiCoreSetAndroidImeInputSettings({
    required AndroidImeInputSettingsDto settings,
  }) async {
    calls.add('saveMobile');
    return mobileSettings = settings;
  }

  @override
  Future<KeyboardSummaryDto> crateApiCoreApplyKeyboard({required String id}) async {
    calls.add('applyKeyboard:$id');
    return selectedKeyboard = KeyboardSummaryDto(
      id: id,
      name: 'Default keyboard',
      builtIn: true,
      current: true,
      hasMnemonics: false,
      recommendedSchemas: const [],
      previewLayoutJson: '{}',
    );
  }

  @override
  Future<List<KeyboardSummaryDto>> crateApiCoreGetKeyboardLibrary() async =>
      [?selectedKeyboard];

  @override
  Future<KeyboardSummaryDto?> crateApiCoreGetRecommendedKeyboardForSchema({
    required String schemaId,
  }) async => null;

  @override
  Future<AccountUserDto> crateApiCoreAccountLogin({
    required String name,
    required String password,
  }) async {
    calls.add('accountLogin:$name');
    return AccountUserDto(id: 42, name: name);
  }

  @override
  Future<String> crateApiCoreFetchAiEntitlement() async =>
      '{"status":"ACTIVE","usage":{"remaining":{"dailyPredict":300,"dailyTransform":20,"monthlyPredict":6000,"monthlyTransform":300},"limits":{"dailyPredict":300,"dailyTransform":20,"monthlyPredict":6000,"monthlyTransform":300},"bonus":{"predict":0,"transform":0}},"channels":{},"plans":[]}';

  @override
  Future<InstallResultDto> crateApiCoreInstallSchemeFromUrl({
    required String url,
    required String schemeKey,
    String? version,
  }) async {
    calls.add('install:$url');
    local = installedLocal;
    return result;
  }

}

Future<Object?> appArgs(Object args) async {
  const codec = StandardMethodCodec();
  final reply = Completer<Object?>();
  TestWidgetsFlutterBinding.instance.channelBuffers.push(
    'keytao/windows',
    codec.encodeMethodCall(MethodCall('appArgs', args)),
    (data) {
      try {
        reply.complete(data == null ? null : codec.decodeEnvelope(data));
      } catch (error, stack) {
        reply.completeError(error, stack);
      }
    },
  );
  return reply.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late PlatformCore core;
  AppController? controller;
  final iosCalls = <String>[];
  final androidCalls = <String>[];
  late Map<String, dynamic> iosKeyboardStatus;
  late Map<String, dynamic> iosVoiceStatus;

  AppController create(BridgePlatform platform) => controller = AppController(
    info: BridgeInfo(
      platform: platform,
      appVersion: 'test',
      userRoot: '/isolated/rime',
    ),
  );

  setUp(() {
    final fixture = ViewController(BridgePlatform.ios);
    core = PlatformCore(fixture.androidSettings!);
    fixture.dispose();
    RustLib.initMock(api: core);
    iosCalls.clear();
    androidCalls.clear();
    iosKeyboardStatus = {'enabled': true, 'fullAccess': true};
    iosVoiceStatus = {
      'enabled': true,
      'permission': 'granted',
      'warmUntil': null,
      'recording': false,
    };
    messenger.setMockMethodCallHandler(IosHost.channel, (call) async {
      iosCalls.add(call.method);
      if (call.method == 'openUrl') {
        expect(call.arguments, {'url': 'https://example.com/keytao'});
        return null;
      }
      return switch (call.method) {
        'getPaths' => {
          'dataDir': '/ios/data',
          'cacheDir': '/ios/cache',
          'userRoot': '/ios/group/keytao',
        },
        'keyboardStatus' => iosKeyboardStatus,
        'voiceStatus' => iosVoiceStatus,
        'openSettings' => null,
        _ => throw StateError('Unexpected iOS method: ${call.method}'),
      };
    });
    messenger.setMockMethodCallHandler(const MethodChannel('keytao/android'), (
      call,
    ) async {
      androidCalls.add(call.method);
      throw StateError('Android host must not be used');
    });
  });

  tearDown(() async {
    controller?.dispose();
    controller = null;
    await core.events.close();
    RustLib.dispose();
    messenger.setMockMethodCallHandler(IosHost.channel, null);
    messenger.setMockMethodCallHandler(
      const MethodChannel('keytao/android'),
      null,
    );
  });

  test(
    'BridgeConfig preserves Tauri Windows paths and iOS App Group paths',
    () async {
      final windows = await bridgeConfig(
        BridgePlatform.windows,
        environment: {'LOCALAPPDATA': r'C:\Users\Test\AppData\Local'},
        resolvedExecutable: r'C:\Program Files\KeyTao\keytao-app.exe',
      );
      expect(
        windows.dataDir,
        r'C:\Users\Test\AppData\Local\ink.rea.keytao-app',
      );
      expect(windows.cacheDir, windows.dataDir);
      expect(windows.resourceDir, r'C:\Program Files\KeyTao');
      final ios = await bridgeConfig(BridgePlatform.ios);
      expect(ios.dataDir, '/ios/data');
      expect(ios.resourceDir, ios.dataDir);
      expect(ios.cacheDir, '/ios/cache');
      expect(ios.userRootOverride, '/ios/group/keytao');
      expect(iosCalls, ['getPaths']);

      messenger.setMockMethodCallHandler(
        const MethodChannel('keytao/android'),
        (call) async {
          androidCalls.add(call.method);
          return switch (call.method) {
            'paths' => {
              'dataDir': '/android/data',
              'cacheDir': '/android/cache',
              'keytaoRoot': '/sdcard/keytao',
              'inputHabitsDir': '/android/no_backup',
            },
            _ => throw StateError('Unexpected Android method: ${call.method}'),
          };
        },
      );
      final android = await bridgeConfig(BridgePlatform.android);
      expect(android.dataDir, '/android/data');
      expect(android.cacheDir, '/android/cache');
      expect(android.userRootOverride, '/sdcard/keytao');
      expect(android.inputHabitsDirOverride, '/android/no_backup');
      expect(androidCalls, ['paths']);
    },
  );

  test(
    'Linux XDG roots and resolved executable retain packaged resources',
    () async {
      for (final xdg in [true, false]) {
        final config = await bridgeConfig(
          BridgePlatform.linux,
          environment: {
            'HOME': '/home/test',
            'XDG_DATA_HOME': xdg ? '/data' : 'relative',
            'XDG_CACHE_HOME': xdg ? '/cache' : '',
          },
          resolvedExecutable: '/usr/lib/KeyTao/keytao-app',
        );
        expect(
          config.dataDir,
          '${xdg ? '/data' : '/home/test/.local/share'}/ink.rea.keytao-app',
        );
        expect(
          config.cacheDir,
          '${xdg ? '/cache' : '/home/test/.cache'}/ink.rea.keytao-app',
        );
        expect(config.resourceDir, '/usr/lib/KeyTao');
      }
      // Exercise an actual symlink, supplying the OS-resolved executable as Dart does.
      final root = await Directory.systemTemp.createTemp('keytao-b3-path-');
      addTearDown(() => root.delete(recursive: true));
      final executable = await File('${root.path}/lib/KeyTao/keytao-app')
          .create(recursive: true);
      final link = await Link('${root.path}/keytao-app')
          .create(executable.path);
      final config = await bridgeConfig(
        BridgePlatform.linux,
        environment: {'HOME': root.path},
        resolvedExecutable: await link.resolveSymbolicLinks(),
      );
      expect(
        config.resourceDir,
        await executable.parent.resolveSymbolicLinks(),
      );
    },
  );

  test('Windows first and later args open input and serialize redeploy after registration', () async {
    final c = create(BridgePlatform.windows)..activePage = AppPage.about;
    core.registrationGate = Completer<void>();
    await c.connectEvents(args: ['keytao-app.exe', 'keytao://ime/redeploy']);
    final refreshing = c.refreshState();
    await settle();
    expect(core.calls, ['register']);
    expect(c.busy, isTrue);
    expect(await c.deploy(), isFalse);
    await appArgs(['keytao://ime/open']);
    await settle();
    expect(c.activePage, AppPage.input);
    core.registrationGate!.complete();
    await refreshing;
    await settle();
    await settle();
    expect(core.args, [
      ['keytao-app.exe', 'keytao://ime/redeploy'],
      ['keytao://ime/open'],
    ]);
    expect(core.calls.where((call) => call == 'redeploy:7'), hasLength(1));
    expect(core.calls, contains('dismiss:7'));
    expect(c.local!.deployed, isTrue);
    expect(c.error, isNull);
    await c.refreshState();
    expect(core.calls.where((call) => call == 'register'), hasLength(1));
    expect(core.calls.where((call) => call == 'search'), hasLength(1));
    await expectLater(
      appArgs(['keytao://ime/open', 12]),
      throwsA(isA<PlatformException>()),
    );
    expect(core.args, hasLength(2));
  });

  test(
    'Windows drops unrecognized keytao:// links without calling handleAppArgs or yanking page, while keeping normal args and AI/open actions',
    () async {
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      final c = create(BridgePlatform.windows)..activePage = AppPage.skin;
      // Cold start with empty args must not call handleAppArgs.
      await c.connectEvents();
      await settle();
      expect(core.args, isEmpty);
      expect(c.activePage, AppPage.skin);

      // Warm unrecognized keytao:// args are dropped without forwarding, page change, or logging their content.
      const secretBad = 'keytao://ime/voice/../secret-token-123';
      await appArgs([secretBad, 'KEYTAO://ime/unknown', ' keytao://ime/open']);
      await settle();
      expect(core.args, isEmpty);
      expect(c.activePage, AppPage.skin);
      expect(logs.any((line) => line.contains('secret-token-123')), isFalse);

      // Warm empty list does not call handleAppArgs.
      await appArgs(const <String>[]);
      await settle();
      expect(core.args, isEmpty);
      expect(c.activePage, AppPage.skin);

      // Normal language-bar open action beside an unrecognized keytao:// link still opens input workbench.
      await appArgs([secretBad, 'keytao://ime/open']);
      await settle();
      expect(core.args, [
        ['keytao://ime/open'],
      ]);
      expect(c.activePage, AppPage.input);

      // AI assistant link switches to AI panel without calling handleAppArgs.
      await appArgs(['keytao://ime/ai-assistant?mode=translate&live=1']);
      await settle();
      expect(core.args, hasLength(1));
      expect(c.activePage, AppPage.ai);
      expect(c.aiWorkbenchRequest?.translate, isTrue);
      expect(c.aiWorkbenchRequest?.live, isTrue);

      // Cold start with keytao://ime/voice does not call handleAppArgs([]).
      final cold = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.windows,
          appVersion: 'test',
          userRoot: '/isolated/rime',
        ),
      )..activePage = AppPage.skin;
      addTearDown(cold.dispose);
      await cold.connectEvents(args: const ['keytao://ime/voice']);
      await settle();
      expect(core.args, hasLength(1));
      expect(cold.takeVoiceRouteRequest(), isTrue);
    },
  );

  test('Windows action waits through another operation and failure is acknowledged once', () async {
    final c = create(BridgePlatform.windows);
    await c.connectEvents();
    await c.refreshState();
    await settle();
    final gate = Completer<void>();
    final running = c.run(() => gate.future);
    core.failDeploy = true;
    await appArgs(['keytao://ime/redeploy']);
    await settle();
    expect(core.calls.where((call) => call.startsWith('redeploy')), isEmpty);
    gate.complete();
    await running;
    await settle();
    await settle();
    expect(core.calls.where((call) => call == 'redeploy:7'), hasLength(1));
    expect(core.calls.where((call) => call == 'dismiss:7'), hasLength(1));
    expect(c.deploySteps.last.state, DeployStepState.failed);
    expect(c.deploySteps.last.message, 'offline redeploy');
    expect(c.unhandledError, isNull);
  });

  test(
    'Windows reports and acknowledges actions when the local check fails',
    () async {
      final c = create(BridgePlatform.windows);
      core.failLocal = true;
      await c.connectEvents(args: ['keytao://ime/redeploy']);
      await c.refreshState();
      await settle();
      await settle();
      expect(core.calls, contains('dismiss:7'));
      expect(core.calls.where((call) => call.startsWith('redeploy')), isEmpty);
      expect(c.deploySteps.last.message, '检查本地方案失败：offline local check');
    },
  );

  test(
    'Linux startup failure remains visible after a successful status read',
    () async {
      final c = create(BridgePlatform.linux);
      core.failStart = true;
      await c.refreshState();
      expect(c.linuxImeError, 'offline Linux start');
      await c.refreshState();
      expect(c.linuxImeError, isNull);
      expect(core.calls.where((call) => call.startsWith('linuxStart')), [
        'linuxStart',
      ]);
    },
  );

  test(
    'Windows status events gate mutations and preserve registration errors',
    () async {
      final c = create(BridgePlatform.windows);
      core.failSearch = true;
      await c.connectEvents();
      await c.refreshState();
      expect(c.imeUiError, AppStrings.windowsSearchFailure('offline search'));
      for (final entry in {
        'registering': AppStrings.registering,
        'repairing': AppStrings.repairing,
        'checking': AppStrings.checkingRegistration,
      }.entries) {
        core.events.add(
          BridgeEvent(
            kind: BridgeEventKind.windowsImeStatus,
            windowsImeStatus: windowsStatus(
              state: entry.key,
              busy: true,
              registered: false,
            ),
          ),
        );
        await settle();
        expect(c.windowsRegistrationLabel, entry.value);
        expect(c.busy, isTrue);
        expect(await c.run(() async => fail('must not run')), isFalse);
      }
      core.windows = windowsStatus(
        state: 'repair_failed',
        registered: false,
        error: 'repair error',
      );
      core.events.add(
        BridgeEvent(
          kind: BridgeEventKind.windowsImeStatus,
          windowsImeStatus: core.windows,
        ),
      );
      await settle();
      expect(c.busy, isFalse);
      expect(c.windowsRegistrationLabel, AppStrings.repairFailed);
      expect(c.windowsImeError, 'repair error');
      await c.refreshWindowsIme();
      expect(core.calls.last, 'windowsStatus');
      expect(c.windowsImeError, 'repair error');
    },
  );

  test('Linux starts once without restart, refreshes status and selects Linux download', () async {
    final c = create(BridgePlatform.linux);
    await c.connectEvents();
    await c.refreshState();
    await c.refreshState();
    c.onResume();
    await settle();
    expect(core.calls.where((call) => call.startsWith('linuxStart')), [
      'linuxStart',
    ]);
    expect(core.calls.where((call) => call == 'linuxStatus'), hasLength(3));
    expect(c.linuxIme, linuxStatus);
    expect(c.error, isNull);
    expect(c.hasOnboarding, isTrue);
  });

  test('iOS keyboard reset selects the default layout and preserves custom phrases', () async {
    final c = create(BridgePlatform.ios);
    expect(await c.saveAndroid({
      'keyboardHeightScale': 115,
      'keyHintVisible': false,
      'phrases': ['Custom phrase'],
    }), isTrue);

    expect(await c.resetAndroidSettings(), isTrue);
    expect(core.calls, contains('applyKeyboard:keytao.qwerty26'));
    expect(c.keyboards.single.id, 'keytao.qwerty26');
    expect(core.mobileSettings.keyboardHeightScale, 100);
    expect(core.mobileSettings.keyHintVisible, isTrue);
    expect(core.mobileSettings.phrases, ['Custom phrase']);
    expect(androidCalls, isEmpty);
  });

  test('iOS installs, deploys and saves mobile settings without Android host calls', () async {
    final c = create(BridgePlatform.ios);
    await c.connectEvents();
    await c.refreshState();
    expect(c.androidSettings, core.mobileSettings);
    expect(c.error, isNull);
    expect(core.calls, isNot(contains('englishMode')));
    expect(await c.saveAndroid({'longPressDelayMs': 350}), isTrue);
    expect(core.mobileSettings.longPressDelayMs, 350);
    expect(await c.openInputMethodSettings(), isTrue);
    expect(await c.open('https://example.com/keytao'), isTrue);
    expect(iosCalls, ['keyboardStatus', 'voiceStatus', 'openSettings', 'openUrl']);
    c.latestRelease = const ReleaseInfoDto(
      version: '1',
      name: '',
      publishedAt: '',
      body: '',
      downloadUrl: 'package',
    );
    expect(c.downloadUrl, 'package');
    expect(await c.install(), isTrue);
    expect(core.calls, contains('install:package'));
    expect(await c.deploy(), isTrue);
    expect(c.local, deployedLocal);
    expect(c.setupReady, isTrue);
    expect(await c.finishOnboarding(), isTrue);
    expect(core.onboardingWrites, 1);
    expect(androidCalls, isEmpty);
    c.latestRelease = const ReleaseInfoDto(
      version: 'v1.3.35',
      name: 'KeyTao v1.3.35',
      publishedAt: '',
      body: '',
      downloadUrl: 'https://dl.keytao.rea.ink/schemes/keytao-v1.3.35.zip',
    );
    expect(c.selectedSchemeAsset, 'keytao-v1.3.35.zip');
  });

  for (final platform in [BridgePlatform.ios, BridgePlatform.android]) {
    test(
      '${platform.name} opens links while busy without changing busy',
      () async {
        final c = create(platform)..busy = true;
        final channel = platform == BridgePlatform.ios
            ? IosHost.channel
            : const MethodChannel('keytao/android');
        final calls = <MethodCall>[];
        var failOpen = false;
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (failOpen) {
            throw PlatformException(
              code: 'open_failed',
              message: 'Browser unavailable',
            );
          }
          return null;
        });

        expect(await c.open('https://example.com/keytao'), isTrue);
        expect(c.busy, isTrue);
        expect(c.error, isNull);
        expect(calls.single.method, 'openUrl');
        expect(calls.single.arguments, {'url': 'https://example.com/keytao'});

        failOpen = true;
        expect(await c.open('https://example.com/keytao'), isFalse);
        expect(c.busy, isTrue);
        expect(c.error, 'Browser unavailable');
        expect(calls, hasLength(2));

        c.dispose();
        controller = null;
        expect(await c.open('https://example.com/keytao'), isFalse);
        expect(calls, hasLength(2));
      },
    );
  }

  test('iOS detects keyboard prerequisites at startup and after resume', () async {
    final c = create(BridgePlatform.ios);
    Future<void> resumeAndWait({required bool enabled, bool? fullAccess}) async {
      final previousCalls = iosCalls.length;
      final refreshed = Completer<void>();
      void onRefreshed() {
        expect(c.busy, isFalse);
        if (!refreshed.isCompleted &&
            iosCalls.length > previousCalls &&
            c.iosKeyboardEnabled == enabled &&
            c.iosKeyboardFullAccess == fullAccess) {
          refreshed.complete();
        }
      }

      c.addListener(onRefreshed);
      try {
        c.onResume();
        expect(c.busy, isFalse);
        await refreshed.future.timeout(const Duration(seconds: 5));
        expect(c.busy, isFalse);
      } finally {
        c.removeListener(onRefreshed);
      }
    }

    iosKeyboardStatus = {'enabled': false, 'fullAccess': true};
    expect(await c.refreshState(), isTrue);
    expect(c.iosKeyboardEnabled, isFalse);
    expect(c.iosKeyboardFullAccess, isNull);
    expect(SetupStep.enable.isComplete(c), isFalse);
    expect(SetupStep.fullAccess.isComplete(c), isFalse);

    for (final status in [
      <String, dynamic>{'enabled': true},
      <String, dynamic>{'enabled': true, 'fullAccess': false},
    ]) {
      iosKeyboardStatus = status;
      expect(await c.refreshState(), isTrue);
      expect(c.iosKeyboardEnabled, isTrue);
      expect(c.iosKeyboardFullAccess, isFalse);
      expect(SetupStep.enable.isComplete(c), isTrue);
      expect(SetupStep.fullAccess.isComplete(c), isFalse);
    }

    iosKeyboardStatus = {'enabled': true, 'fullAccess': true};
    await resumeAndWait(enabled: true, fullAccess: true);
    expect(c.iosKeyboardEnabled, isTrue);
    expect(c.iosKeyboardFullAccess, isTrue);
    expect(SetupStep.fullAccess.isComplete(c), isTrue);

    iosKeyboardStatus = {'enabled': false, 'fullAccess': null};
    await resumeAndWait(enabled: false);
    expect(c.iosKeyboardEnabled, isFalse);
    expect(c.iosKeyboardFullAccess, isNull);
    expect(SetupStep.enable.isComplete(c), isFalse);
    expect(SetupStep.fullAccess.isComplete(c), isFalse);
    expect(
      iosCalls.where((call) => call == 'keyboardStatus'),
      hasLength(5),
    );
    expect(
      iosCalls.where((call) => call == 'voiceStatus'),
      hasLength(5),
    );
    expect(androidCalls, isEmpty);
    expect(c.error, isNull);
  });

  test(
    'cloud prediction settings load and toggle on Linux, Windows, and macOS',
    () async {
      for (final platform in [
        BridgePlatform.linux,
        BridgePlatform.windows,
        BridgePlatform.macOs,
      ]) {
        core.cloudPredictionSettings = const CloudPredictionSettingsDto(
          enabled: false,
          composing: true,
          trigger: CloudPredictionTriggerDto.auto,
          delayMs: 650,
          digitSelect: false,
          contextChars: 24,
        );
        final c = create(platform)
          ..accountUser = const AccountUserDto(id: 1, name: 'tester');

        expect(await c.refreshState(), isTrue);
        await settle();

        expect(
          c.cloudPredictionSettings,
          isNotNull,
          reason: 'cloudPredictionSettings should load on $platform',
        );
        expect(c.cloudPredictionSettings!.enabled, isFalse);

        expect(
          await c.saveCloudPrediction(enabled: true),
          isTrue,
          reason: 'saveCloudPrediction should work on $platform',
        );
        expect(c.cloudPredictionSettings!.enabled, isTrue);
        expect(core.cloudPredictionSettings.enabled, isTrue);
      }
    },
  );

  test(
    'logging in enables cloud prediction by default on all platforms',
    () async {
      for (final platform in [
        BridgePlatform.linux,
        BridgePlatform.windows,
        BridgePlatform.macOs,
        BridgePlatform.ios,
      ]) {
        core.cloudPredictionSettings = const CloudPredictionSettingsDto(
          enabled: false,
          composing: true,
          trigger: CloudPredictionTriggerDto.auto,
          delayMs: 650,
          digitSelect: false,
          contextChars: 24,
        );
        final c = create(platform);
        expect(await c.login('tester', 'secret'), isTrue);
        expect(
          c.cloudPredictionSettings?.enabled,
          isTrue,
          reason: 'login should enable cloud prediction on $platform',
        );
        expect(core.cloudPredictionSettings.enabled, isTrue);
      }

      // Android also enables cloud prediction once storage is ready.
      core.cloudPredictionSettings = const CloudPredictionSettingsDto(
        enabled: false,
        composing: true,
        trigger: CloudPredictionTriggerDto.auto,
        delayMs: 650,
        digitSelect: false,
        contextChars: 24,
      );
      final android = create(BridgePlatform.android)
        ..storage = {'granted': true, 'writable': true};
      expect(await android.login('tester', 'secret'), isTrue);
      expect(android.cloudPredictionSettings?.enabled, isTrue);
      expect(core.cloudPredictionSettings.enabled, isTrue);
    },
  );
}
