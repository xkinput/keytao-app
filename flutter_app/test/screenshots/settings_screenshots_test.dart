import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show AddonStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/account/login.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/shell.dart';

import 'shots.dart';

const _pages = {
  'input': '输入与候选',
  'gesture': '手势与删除',
  'display': '键盘尺寸与布局',
  'tools': '工具栏、剪贴板与语音',
  'system': '系统与应用',
};

const _voice = <String, dynamic>{
  'enabled': true,
  'ready': false,
  'engineInstalled': true,
  'engineSelected': false,
  'permissionGranted': false,
  'preferredEngineComponent': 'none',
  'engines': [
    {
      'label': '讯飞语记',
      'component': 'com.iflytek.vnote/.speech.RecognitionService',
    },
    {
      'label': 'Google 语音服务',
      'component': 'com.google.android.tts/.RecognitionService',
    },
    {
      'label': 'Sherpa 离线识别',
      'component': 'com.k2fsa.sherpa.onnx/.RecognitionService',
    },
  ],
};

/// Keeps what the page saves.
class _Phone extends ShotController {
  _Phone(super.platform) {
    candidatePageSize = 6;
    iosKeyboardEnabled = false;
    if (isAndroid) voiceInput = {..._voice};
    if (isIos && androidSettings != null) {
      final s = androidSettings!;
      androidSettings = AndroidImeInputSettingsDto(
        hapticsEnabled: s.hapticsEnabled,
        hapticIntensity: s.hapticIntensity,
        enterKeyBehavior: s.enterKeyBehavior,
        keyPreviewEnabled: s.keyPreviewEnabled,
        longPressDelayMs: s.longPressDelayMs,
        keyboardHeightScale: s.keyboardHeightScale,
        deleteSpeed: s.deleteSpeed,
        englishMode: s.englishMode,
        backspaceGestureMode: s.backspaceGestureMode,
        keyboardHeightDp: s.keyboardHeightDp,
        candidateBarHeightDp: s.candidateBarHeightDp,
        swipeThresholdDp: s.swipeThresholdDp,
        keySoundEnabled: s.keySoundEnabled,
        keySoundVolume: s.keySoundVolume,
        keyHintVisible: s.keyHintVisible,
        mnemonicHintsEnabled: s.mnemonicHintsEnabled,
        flickKeysEnabled: s.flickKeysEnabled,
        numberRowEnabled: s.numberRowEnabled,
        candidateFontScale: s.candidateFontScale,
        doubleSpacePeriodEnabled: s.doubleSpacePeriodEnabled,
        symbolAutoReturn: s.symbolAutoReturn,
        phrases: s.phrases,
        clipboardHistoryEnabled: s.clipboardHistoryEnabled,
        clipboardHistoryLimit: s.clipboardHistoryLimit,
        clipboardSuggestionEnabled: s.clipboardSuggestionEnabled,
        clipboardSuggestionTimeoutSec: s.clipboardSuggestionTimeoutSec,
        clipboardReturnAfterPaste: s.clipboardReturnAfterPaste,
        clipboardHideSensitive: s.clipboardHideSensitive,
        floatingPortraitEnabled: s.floatingPortraitEnabled,
        floatingPortraitScale: s.floatingPortraitScale,
        floatingLandscapeEnabled: s.floatingLandscapeEnabled,
        floatingLandscapeScale: s.floatingLandscapeScale,
        configPath: 'App Group/group.ink.rea.keytao/keytao/keyboard.yaml',
        keyboardLayoutJson: s.keyboardLayoutJson,
        reloadStampPath: s.reloadStampPath,
        message: s.message,
      );
    }
  }

  @override
  Future<bool> saveAndroid(Map<String, Object> patch) async {
    androidSettings = patchAndroidSettings(androidSettings!, patch);
    notifyListeners();
    return true;
  }
}

/// What the account page asks the core for.
class _Core extends ShotCore {
  static Future<AccountStatsDto> Function() stats = _stats;
  static Future<AccountStatsDto> _stats() async => const AccountStatsDto(
    batchesCount: 36,
    pullRequestsCount: 412,
    submittedBatches: 2,
    publishedBatches: 31,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      switch (invocation.memberName) {
        #crateApiCoreGetAccountStats => stats(),
        #crateApiCoreCompleteOnboarding => Future<void>.value(),
        _ => super.noSuchMethod(invocation),
      };
}

/// Signs in only on demand and keeps what the shot sets.
class _Account extends ShotController {
  _Account(super.platform);

  void rebuild() => notifyListeners();
  @override
  Future<void> refreshAiEntitlement() async {}
  @override
  Future<bool> open(String value) async => true;

  @override
  void signIn() {
    accountUser = const AccountUserDto(
      id: 1,
      nickname: '键友',
      email: 'rime@example.invalid',
      level: AccountLevelDto(value: 3, name: '编辑', approvedCount: 125),
      badges: [
        AccountBadgeDto(key: 'sponsor', name: '赞助者'),
        AccountBadgeDto(key: 'admin', name: '管理员'),
      ],
    );
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': 'ACTIVE',
        'planName': 'Pro',
        'expiresAt': '2027-01-18',
        'plans': const [],
        'channels': const {},
        'usage': {
          'bonus': {'predict': 0, 'transform': 0},
          'remaining': {
            'dailyPredict': 932,
            'dailyTransform': 68,
            'monthlyPredict': 19158,
            'monthlyTransform': 986,
          },
          'limits': {
            'dailyPredict': 1200,
            'dailyTransform': 80,
            'monthlyPredict': 25000,
            'monthlyTransform': 1200,
          },
        },
      }),
    );
  }
}

/// Knows the releases of the prototype.
class _Setup extends ShotController {
  _Setup(super.platform) {
    const version = '2026.12.20';
    latestRelease = const ReleaseInfoDto(
      version: version,
      name: version,
      publishedAt: version,
      body: '- 新增 128 个词条\n- 修正 6 处编码\n- 调整重码顺序',
      downloadUrl: 'https://dl.keytao.rea.ink/keytao-mac.zip',
    );
  }

  @override
  Future<bool> openInputMethodSettings() async => true;

  @override
  String? latestSchemeVersionFor(String key) => const {
    'keytao': '2026.12.20',
    'xmjd': '2026.11.08',
    'txjx': '2026.10.30',
    'keydo': '2026.09.14',
    'snow_jiandao': '2026.08.02',
  }[key];
}

/// Shows [page] in place of the App, which keeps a controller of its own.
Future<void> _replace(Shots s, ShotController c, Widget page) async {
  await s.open(ShotController(c.info.platform), page: AppPage.settings);
  addTearDown(c.dispose);
  Navigator.of(s.tester.element(find.byType(AppShell))).push(
    PageRouteBuilder<void>(
      transitionDuration: Duration.zero,
      pageBuilder: (_, _, _) =>
          ListenableBuilder(listenable: c, builder: (_, _) => page),
    ),
  );
  await s.settle();
}

Future<void> _onboarding(Shots s) async {
  Future<ShotController> open(
    BridgePlatform platform,
    String name, [
    void Function(ShotController c)? change,
  ]) async {
    final c = _Setup(platform)
      ..operationLogs.clear()
      ..deploySteps.clear();
    change?.call(c);
    await _replace(s, c, OnboardingPage(controller: c, onFinished: () {}));
    await s.shoot('onboarding-$name');
    return c;
  }

  if (s.phone) {
    void android(ShotController c, {bool on = true, bool chosen = true}) => c
      ..ime = {'enabled': on, 'selected': on && chosen, 'canShowPicker': on}
      ..storage = {
        'granted': false,
        'writable': false,
        'canOpenSettings': true,
        'path': '/storage/emulated/0/rime',
      };
    await open(BridgePlatform.android, 'android', (c) => android(c, on: false));
    await open(
      BridgePlatform.android,
      'android-select',
      (c) => android(c, chosen: false),
    );
    await open(BridgePlatform.android, 'android-storage', android);
    await open(BridgePlatform.android, 'android-ready', (c) {
      android(c);
      c.storage = {...c.storage!, 'granted': true, 'writable': true};
    });
    await open(BridgePlatform.android, 'android-error', (c) {
      android(c);
      c
        ..ime!['message'] = 'KeyTao 已启用'
        ..error = '无法打开系统设置';
    });
    await open(BridgePlatform.ios, 'ios', (c) => c.iosKeyboardEnabled = false);
    await open(
      BridgePlatform.ios,
      'ios-access',
      (c) => c
        ..iosKeyboardEnabled = true
        ..iosKeyboardFullAccess = false,
    );
    await s.tap(find.text(AppStrings.openSystemSettings));
    await s.shoot('onboarding-ios-access-probe');
    return;
  }

  void missing(ShotController c, {bool scheme = false}) => c
    ..macosIme = MacosImeStatusDto(
      installed: scheme,
      appPath: scheme ? '/Library/Input Methods/KeyTao.app' : null,
      message: scheme ? '' : '未检测到 KeyTao 输入法组件',
    )
    ..installedPackages = const []
    ..local = const LocalSchemaDto(
      installed: false,
      deployed: false,
      schemas: [],
    );
  const mac = BridgePlatform.macOs;
  await open(mac, 'component', missing);
  await open(mac, 'install', (c) => missing(c, scheme: true));
  await s.tap(find.text('更新内容'));
  await s.shoot('onboarding-changelog');
  await open(mac, 'install-xmjd', (c) {
    missing(c, scheme: true);
    c
      ..scheme = 'xmjd'
      ..schemeRelease = const SchemeReleaseDto(
        scheme: 'xmjd',
        label: '星猫键道',
        version: '2026.11.08',
        name: '2026.11.08',
        downloadUrl: 'https://dl.keytao.rea.ink/xmjd6.zip',
        assetName: 'xmjd6.zip',
      );
  });
  await open(mac, 'installing', (c) {
    missing(c, scheme: true);
    c
      ..busy = true
      ..operation = OperationKind.install
      ..operationLogs.addAll(const [
        '[09:40:58] [INSTALL] 键道6 已写入用户目录',
        '[09:41:06] [DEPLOY] 键道6 部署完成',
      ])
      ..installProgress = const InstallProgressDto(
        stage: 'downloading',
        percent: 40,
        message: '正在下载键道6',
      );
  });
  await open(mac, 'install-error', (c) {
    missing(c, scheme: true);
    c.installError = '下载失败：连接超时';
  });
  void deployable(ShotController c) => c
    ..installedPackages = const [
      InstalledPackageDto(
        schemeKey: 'keytao',
        version: '2026.12.20',
        active: true,
        hasPackageZip: true,
      ),
    ]
    ..addon = const AddonStatusDto(
      installed: true,
      deployed: false,
      version: '2026.01.01',
      englishAvailable: true,
    )
    ..local = const LocalSchemaDto(
      installed: true,
      deployed: false,
      schemas: ['keytao'],
    );
  await open(mac, 'deploy', deployable);
  await open(mac, 'deploying', (c) {
    deployable(c);
    c
      ..busy = true
      ..operation = OperationKind.deploy
      ..operationLogs.add('[14:21:05] [DEPLOY] 键道6')
      ..deploySteps.addAll(const [
        DeployStep('键道6', DeployStepState.ok),
        DeployStep('Easy English', DeployStepState.neutral),
      ]);
  });
  await open(mac, 'deploy-failed', (c) {
    deployable(c);
    c
      ..operationLogs.addAll(const [
        '[09:40:58] [INSTALL] 键道6 已写入用户目录',
        '[09:41:06] [DEPLOY] 键道6 部署完成',
      ])
      ..deploySteps.addAll(const [
        DeployStep('冰雪键道：缺少词典 jdbx.extended', DeployStepState.failed),
        DeployStep('Easy English', DeployStepState.neutral),
      ]);
  });
  await s.tap(find.text('日志 (2)'));
  await s.shoot('onboarding-logs');
  await open(mac, 'finish');
}

Future<void> _account(Shots s) async {
  final platform = s.phone ? BridgePlatform.ios : BridgePlatform.macOs;
  Future<void> open(_Account c, {String? name}) async {
    await s.open(c, page: AppPage.settings);
    unawaited(
      showAccountDialog(
        s.tester.element(find.byType(AppShell)),
        c,
        initialUsername: name,
      ),
    );
    await s.settle();
  }

  Future<void> close() async {
    Navigator.of(s.tester.element(find.byType(DialogPane))).pop();
    await s.settle();
  }

  var c = _Account(platform);
  await open(c);
  await s.shoot('account-login');
  await s.tap(find.text('或使用账号密码直接登录'));
  await s.shoot('account-form');
  await s.tap(find.text('收起账号密码直接登录'));
  await s.tap(find.byKey(const ValueKey('login-browser-button')));
  await s.shoot('account-waiting');
  await close();
  c = _Account(platform);
  await open(c, name: 'jianyou');
  c
    ..accountError = '请输入用户名和密码。'
    ..rebuild();
  await s.shoot('account-password');
  c
    ..accountError = null
    ..loggingIn = true
    ..rebuild();
  await s.shoot('account-signing-in');
  c.loggingIn = false;
  await close();

  _Core.stats = () => Completer<AccountStatsDto>().future;
  await open(_Account(platform)..signIn());
  await s.shoot('account-me-loading');
  await close();
  _Core.stats = () async => throw StateError('offline');
  await open(_Account(platform)..signIn());
  await s.shoot('account-me-error');
  await close();
  _Core.stats = _Core._stats;
  await open(_Account(platform)..signIn());
  await s.shoot('account-me');
  await s.tap(find.text('退出登录'));
  await s.shoot('account-logout');
  await s.tap(find.text('取消'));
  await close();
}

Future<void> _guide(Shots s) async {
  final platform = s.phone ? BridgePlatform.ios : BridgePlatform.macOs;
  for (final signedIn in [false, true]) {
    final c = _Account(platform);
    if (signedIn) c.signIn();
    await _replace(
      s,
      c,
      AmbientGround(
        child: PageScaffold(
          title: 'AI 智能服务',
          form: true,
          children: [
            AiSetupGuide(
              controller: c,
              enablePrediction: signedIn ? () {} : null,
              onOpenPlan: () {},
              accessibilityBuilder: c.isMobile
                  ? null
                  : (_) => const AppCard(title: '跨应用一键纠错权限（辅助功能）'),
            ),
          ],
        ),
      ),
    );
    await s.shoot('guide-${signedIn ? 'signed-in' : 'signed-out'}');
  }
}

void main() {
  group('onboarding', () => shots(_onboarding, core: _Core.new));
  group('account', () => shots(_account, core: _Core.new));
  group('guide', () => shots(_guide, core: _Core.new));
  group('settings', () => shots(_settings, core: _Core.new));
}

Future<void> _settings(Shots s) async {
  if (s.phone) return _phone(s);
  const page = AppPage.settings;

  Future<void> shoot(
    BridgePlatform platform,
    String name, [
    void Function(ShotController c)? change,
  ]) async {
    final c = ShotController(platform);
    change?.call(c);
    await s.open(c, page: page);
    await s.shootFull(name);
  }

  await shoot(BridgePlatform.macOs, 'settings');
  await shoot(BridgePlatform.windows, 'settings-windows');
  await shoot(BridgePlatform.linux, 'settings-linux');
  await shoot(
    BridgePlatform.macOs,
    'settings-macos-pending',
    (c) => c.local = const LocalSchemaDto(
      installed: true,
      deployed: false,
      schemas: ['keytao'],
    ),
  );
  await shoot(BridgePlatform.macOs, 'settings-macos-none', (c) {
    c
      ..installedPackages = []
      ..local = const LocalSchemaDto(
        installed: false,
        deployed: false,
        schemas: [],
      );
  });
  await shoot(
    BridgePlatform.macOs,
    'settings-macos-missing',
    (c) => c.macosIme = const MacosImeStatusDto(installed: false, message: ''),
  );
  await shoot(
    BridgePlatform.windows,
    'settings-windows-partial',
    (c) => c.windowsIme = ShotController.windowsImeOf('partial'),
  );
  await shoot(BridgePlatform.windows, 'settings-windows-failed', (c) {
    c
      ..windowsIme = ShotController.windowsImeOf('repair_failed')
      ..windowsImeError = '注册 KeyTao TSF 失败：拒绝访问 (0x80070005)';
  });
  await shoot(
    BridgePlatform.windows,
    'settings-windows-missing',
    (c) => c.windowsIme = const WindowsImeStatusDto(
      packaged: false,
      registered: false,
      registeredDll: false,
      profileEnabled: false,
      registrationBusy: false,
      registrationState: 'missing_runtime',
      profileStatus: '',
      message: '',
    ),
  );
  await shoot(BridgePlatform.windows, 'settings-windows-checking', (c) {
    c.windowsIme = null;
  });
  await shoot(BridgePlatform.linux, 'settings-linux-stopped', (c) {
    c
      ..linuxIme = const LinuxImeStatusDto(
        kdeSession: true,
        kdeConfigured: false,
        running: false,
        command: '/usr/bin/keytao-ime',
        kdeNativeProcesses: 0,
        fallbackProcesses: 0,
        message: '',
      )
      ..linuxImeError = 'keytao-ime 未在运行';
  });
  await shoot(BridgePlatform.macOs, 'settings-busy', (c) => c.busy = true);

  await s.open(ShotController(BridgePlatform.macOs), page: page);
  await s.tap(find.bySemanticsLabel('切换中英键：跟随方案'));
  await s.shoot('settings-keys');
  await s.tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await s.settle();
  await s.tap(find.byKey(const ValueKey('english-switch-key-record-button')));
  await s.shoot('settings-recorder-empty');
  await s.tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await s.tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await s.tester.sendKeyEvent(LogicalKeyboardKey.space);
  await s.tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await s.tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await s.shoot('settings-recorder');
  await s.tap(find.text('取消'));
  await s.tap(find.byKey(const ValueKey('switcher-hotkey-record-button')));
  await s.tester.sendKeyEvent(LogicalKeyboardKey.keyA);
  await s.shoot('settings-recorder-error');
}

Finder _switch(String field) => find.descendant(
  of: find.byKey(ValueKey('mobile-toggle-$field')),
  matching: find.byType(AppSwitch),
);

Future<void> _phone(Shots s) async {
  for (final platform in [BridgePlatform.ios, BridgePlatform.android]) {
    final name = platform.name;
    _Phone fresh() => _Phone(platform);

    Future<AppController> open([String? page, ShotController? c]) async {
      c ??= fresh();
      await s.open(c, page: AppPage.settings);
      if (page != null) {
        await s.tap(find.byKey(ValueKey('settings-page-${_pages[page]}')));
      }
      return c;
    }

    await open();
    await s.shoot('settings-$name');
    await s.shootFull('settings-$name-full');
    for (final page in _pages.keys) {
      await open(page);
      await s.shoot('settings-$name-$page');
      await s.shootFull('settings-$name-$page-full');
    }

    await open(
      'display',
      fresh()
        ..androidSettings = patchAndroidSettings(
          fresh().androidSettings!,
          const {'floatingPortraitScale': 80},
        ),
    );
    await s.tap(_switch('floatingPortraitEnabled'));
    await s.shoot('settings-$name-display-portrait');
    await open('display');
    await s.tap(_switch('floatingLandscapeEnabled'));
    await s.shoot('settings-$name-display-landscape-full');
    await s.tap(_switch('floatingLandscapeEnabled'));
    await s.shoot('settings-$name-display-landscape');
    await open('system');
    await s.tap(find.byKey(const ValueKey('settings-reset-keyboard')));
    await s.shoot('settings-$name-reset');

    if (platform == BridgePlatform.ios) {
      await open('input');
      await s.tap(find.byType(AppSelect<int>));
      await s.shoot('settings-ios-count');
      await open(
        'input',
        fresh()
          ..addon = const AddonStatusDto(
            installed: false,
            deployed: false,
            version: '',
            englishAvailable: false,
          ),
      );
      await s.shoot('settings-ios-no-english');
      await open(
        null,
        fresh()
          ..iosKeyboardEnabled = true
          ..iosKeyboardFullAccess = true,
      );
      await s.shoot('settings-ios-ready');
      await open(
        null,
        fresh()
          ..iosKeyboardEnabled = true
          ..iosKeyboardFullAccess = false,
      );
      await s.shoot('settings-ios-access');
      continue;
    }
    await s.open(fresh(), page: AppPage.settings);
    await s.tap(find.byIcon(AppIcons.chevronDown).first);
    await s.shoot('settings-android-open');
    await open(
      null,
      fresh()
        ..ime = {'enabled': true, 'selected': false, 'canShowPicker': true},
    );
    await s.shoot('settings-android-pending');
    for (final (state, on) in const [('off', false), ('files', true)]) {
      await open(
        null,
        fresh()
          ..ime = {'enabled': on, 'selected': on, 'canShowPicker': on}
          ..storage = {
            'granted': false,
            'writable': false,
            'canOpenSettings': true,
            'path': '/storage/emulated/0/rime',
          },
      );
      await s.shoot('settings-android-$state');
    }
    await open('tools');
    await s.tap(find.text('当前语音引擎'));
    await s.shoot('settings-android-engine');
    await open(
      'tools',
      fresh()
        ..voiceInput = {
          ..._voice,
          'engineSelected': true,
          'selectedEngineName': 'Sherpa 离线识别',
          'permissionGranted': true,
          'ready': true,
        },
    );
    await s.shoot('settings-android-voice');
    const google = {
      'engineSelected': true,
      'selectedEngineName': 'Google 语音服务',
      'hasModelSettings': true,
    };
    for (final MapEntry(key: state, value: status) in const {
      'none': {'engineInstalled': false, 'engines': <Object>[]},
      'gone': {'selectionInvalid': true, 'permissionGranted': true},
      'mic': google,
      'denied': {...google, 'permissionPermanentlyDenied': true},
      'ready': {...google, 'permissionGranted': true, 'ready': true},
    }.entries) {
      await open('tools', fresh()..voiceInput = {..._voice, ...status});
      await s.shoot('settings-android-voice-$state');
    }
  }
}
