import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/platform/ios_host.dart';
import 'package:keytao/src/rust/api/core.dart' show SpeechModelStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart' show SettingTile;
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart'
    show SettingsSubPage;
import 'package:keytao/src/ui/features/settings/phone_settings.dart';
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/features/settings/voice_section.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;
import 'skin_fixture.dart' show SkinController, SkinCore;
import 'view_fixture.dart';

const _manifestBytes = 254208320;
const _updateBytes = 340000000;

SpeechModelStatusDto _model(
  String kind, {
  int done = 0,
  int total = 0,
  bool installed = false,
  int availableBytes = _manifestBytes,
  int installedBytes = _manifestBytes,
}) => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: kind,
  installed: installed,
  done: BigInt.from(done),
  total: BigInt.from(total),
  version: installed ? '2026-06-21-a' : null,
  size: installed ? BigInt.from(installedBytes) : null,
  installedVersion: installed ? '2026-06-21-a' : null,
  installedSize: installed ? BigInt.from(installedBytes) : null,
  availableVersion: kind == 'update' ? '2026-07-01-b' : '2026-06-21-a',
  availableSize: BigInt.from(availableBytes),
);

Map<String, dynamic> _iosVoiceStatus({
  bool enabled = true,
  String permission = 'granted',
  double? warmUntil,
  bool recording = false,
}) => {
  'enabled': enabled,
  'permission': permission,
  'warmUntil': warmUntil,
  'recording': recording,
};

class _FakeIosHost extends IosHost {
  _FakeIosHost(this.calls);

  final List<String> calls;
  bool keyboardEnabled = true;
  bool? keyboardFullAccess = true;
  bool enabled = true;
  String permission = 'granted';
  double? warmUntil;
  bool recording = false;
  bool failEndWarmSession = false;
  String Function(String current)? onRequestPermission;

  Map<String, dynamic> get currentVoice => _iosVoiceStatus(
    enabled: enabled,
    permission: permission,
    warmUntil: warmUntil,
    recording: recording,
  );

  @override
  Future<Map<String, dynamic>> keyboardStatus() async {
    calls.add('keyboardStatus');
    return {
      'enabled': keyboardEnabled,
      'fullAccess': keyboardEnabled ? keyboardFullAccess : null,
    };
  }

  @override
  Future<Map<String, dynamic>> voiceStatus() async {
    calls.add('voiceStatus');
    return currentVoice;
  }

  @override
  Future<Map<String, dynamic>> setVoiceInputEnabled(bool value) async {
    calls.add('setVoiceInputEnabled:$value');
    enabled = value;
    if (!value) {
      warmUntil = null;
      recording = false;
    }
    return currentVoice;
  }

  @override
  Future<Map<String, dynamic>> requestVoicePermission() async {
    calls.add('requestVoicePermission:$permission');
    if (onRequestPermission case final handler?) {
      permission = handler(permission);
    }
    return currentVoice;
  }

  @override
  Future<Map<String, dynamic>> endVoiceWarmSession() async {
    calls.add('endVoiceWarmSession');
    if (failEndWarmSession) {
      throw PlatformException(code: 'voice', message: '无法停止录音会话');
    }
    warmUntil = null;
    recording = false;
    return currentVoice;
  }

  @override
  Future<void> openSettings() async {
    calls.add('openSettings');
  }
}

(AppController, FakeCore, _FakeIosHost) _createIosVoice({
  bool enabled = true,
  String permission = 'granted',
  bool fullAccess = true,
  double? warmUntil,
  SpeechModelStatusDto? speechModel,
}) {
  final api = FakeCore()
    ..speechModelStatus = speechModel ?? _model('none');
  RustLib.initMock(api: api);
  addTearDown(() async {
    await api.events.close();
    RustLib.dispose();
  });

  final ios = _FakeIosHost(api.calls)
    ..keyboardEnabled = true
    ..keyboardFullAccess = fullAccess
    ..enabled = enabled
    ..permission = permission
    ..warmUntil = warmUntil;

  final c = AppController(
    info: const BridgeInfo(
      platform: BridgePlatform.ios,
      appVersion: 'test',
      userRoot: '/isolated/keytao',
    ),
    ios: ios,
  )
    ..iosKeyboardEnabled = true
    ..iosKeyboardFullAccess = fullAccess
    ..voiceInput = ios.currentVoice
    ..speechModel = api.speechModelStatus;
  addTearDown(c.dispose);
  return (c, api, ios);
}

Future<void> _pumpVoice(
  WidgetTester tester,
  AppController controller, {
  Size size = const Size(390, 844),
  Brightness brightness = Brightness.light,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final dispatcher = tester.platformDispatcher
    ..platformBrightnessTestValue = brightness;
  addTearDown(dispatcher.clearPlatformBrightnessTestValue);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: BridgePlatform.ios,
      scheme: brightness == Brightness.dark
          ? UiColorSchemeDto.dark
          : UiColorSchemeDto.light,
      home: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => SettingsSubPage(
          title: ToolsPage.title,
          children: [VoiceSection(controller: controller)],
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  group('iOS voice page states on phone (390px) and iPad, light and dark', () {
    for (final (device, size) in const [
      ('phone-390', Size(390, 844)),
      ('ipad', Size(1024, 1366)),
    ]) {
      for (final brightness in Brightness.values) {
        testWidgets(
          '$device ${brightness.name} renders all iOS voice states cleanly',
          (tester) async {
            final (c, _, ios) = _createIosVoice(
              speechModel: _model('none'),
            );
            await _pumpVoice(tester, c, size: size, brightness: brightness);

            // 1. Model not downloaded (none) -> needsSetup + banner + download row + engine row.
            expect(find.text('请点击系统键盘底部的听写按钮使用语音输入'), findsNothing);
            expect(find.text(AppStrings.voiceEngine), findsOneWidget);
            expect(find.text(AppStrings.voiceInputEnabled), findsOneWidget);
            expect(find.text(AppStrings.voicePermission), findsOneWidget);
            expect(find.text(AppStrings.voicePermissionGranted), findsOneWidget);
            expect(find.text('完全访问'), findsNothing);
            expect(find.text(AppStrings.needsSetup), findsOneWidget);
            expect(find.text('SenseVoice 离线模型尚未下载。'), findsOneWidget);
            expect(find.text('下载模型'), findsOneWidget);
            expect(find.text('离线模型'), findsOneWidget);
            expect(find.text('普通话、粤语、英、日、韩 · 254 MB'), findsOneWidget);
            expect(
              find.byKey(const ValueKey('speech-model-download')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            // 2. Downloading -> progress bar + cancel button, banner stays without download button.
            c.speechModel = _model(
              'downloading',
              done: 106767494,
              total: _manifestBytes,
            );
            c.notifyListeners();
            await tester.pump();
            expect(find.text(AppStrings.needsSetup), findsOneWidget);
            expect(find.text('SenseVoice 离线模型尚未下载。'), findsOneWidget);
            expect(find.text('下载模型'), findsNothing);
            expect(find.text('正在下载 107 / 254 MB'), findsOneWidget);
            expect(
              find.byKey(const ValueKey('speech-model-cancel')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            // 3. Ready -> 已就绪, no banner, no Full Access row, delete icon visible.
            c.speechModel = _model('ready', installed: true);
            c.notifyListeners();
            await tester.pump();
            expect(find.text(AppStrings.ready), findsOneWidget);
            expect(find.text('SenseVoice 离线模型尚未下载。'), findsNothing);
            expect(find.text('完全访问'), findsNothing);
            expect(find.text('已下载 · 254 MB'), findsOneWidget);
            expect(
              find.byKey(const ValueKey('speech-model-delete')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            // 4. Update available -> stays 已就绪, shows update + delete.
            c.speechModel = _model(
              'update',
              installed: true,
              availableBytes: _updateBytes,
            );
            c.notifyListeners();
            await tester.pump();
            expect(find.text(AppStrings.ready), findsOneWidget);
            expect(find.text('有新版本 · 340 MB'), findsOneWidget);
            expect(
              find.byKey(const ValueKey('speech-model-update')),
              findsOneWidget,
            );
            expect(
              find.byKey(const ValueKey('speech-model-delete')),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            // 5. Permission undetermined -> 待配置 + permission banner + 未开启 row.
            c.speechModel = _model('ready', installed: true);
            c.voiceInput = _iosVoiceStatus(permission: 'undetermined');
            c.notifyListeners();
            await tester.pump();
            expect(find.text(AppStrings.needsSetup), findsOneWidget);
            expect(find.text(AppStrings.voiceRequestPermission), findsOneWidget);
            expect(find.text(AppStrings.voicePermissionMissing), findsOneWidget);
            expect(tester.takeException(), isNull);

            // 6. Permission denied -> 待配置 + open settings banner button.
            c.voiceInput = _iosVoiceStatus(permission: 'denied');
            c.notifyListeners();
            await tester.pump();
            expect(find.text(AppStrings.needsSetup), findsOneWidget);
            expect(
              find.text(AppStrings.voiceOpenPermissionSettings),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            // 7. Full Access missing -> 待配置 + 「完全访问」 row that opens system settings.
            c.voiceInput = _iosVoiceStatus(permission: 'granted');
            c.iosKeyboardFullAccess = false;
            c.notifyListeners();
            await tester.pump();
            expect(find.text(AppStrings.needsSetup), findsOneWidget);
            final fullAccessRow = find.byKey(
              const ValueKey('ios-voice-full-access'),
            );
            expect(fullAccessRow, findsOneWidget);
            expect(find.text('完全访问'), findsOneWidget);
            await tester.tap(fullAccessRow);
            await tester.pumpAndSettle();
            expect(ios.calls, contains('openSettings'));
            expect(tester.takeException(), isNull);

            // 8. Switched off -> 已关闭, no warning banner.
            c.iosKeyboardFullAccess = true;
            c.voiceInput = _iosVoiceStatus(enabled: false);
            c.notifyListeners();
            await tester.pump();
            expect(find.text('已关闭'), findsOneWidget);
            expect(find.text('SenseVoice 离线模型尚未下载。'), findsNothing);
            expect(tester.takeException(), isNull);

            // 9. Checking (voiceInput == null) -> 检测中.
            c.voiceInput = null;
            c.notifyListeners();
            await tester.pump();
            expect(find.text(AppStrings.checking), findsWidgets);
            expect(tester.takeException(), isNull);

            await tester.pumpWidget(const SizedBox.shrink());
          },
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
        );
      }
    }
  });

  group('iOS voice controller with fake host', () {
    test('switch toggles via IosHost and updates ready state', () async {
      final (c, api, ios) = _createIosVoice(
        speechModel: _model('ready', installed: true),
        warmUntil: 123456.0,
      );
      expect(c.iosVoiceReady, isTrue);

      expect(await c.setVoiceInputEnabled(false), isTrue);
      expect(api.calls, ['setVoiceInputEnabled:false']);
      expect(c.voiceInput?['enabled'], isFalse);
      expect(c.voiceInput?['warmUntil'], isNull);
      expect(c.iosVoiceReady, isFalse);

      expect(await c.setVoiceInputEnabled(true), isTrue);
      expect(api.calls, [
        'setVoiceInputEnabled:false',
        'setVoiceInputEnabled:true',
      ]);
      expect(c.voiceInput?['enabled'], isTrue);
      expect(c.iosVoiceReady, isTrue);
      expect(ios.enabled, isTrue);
    });

    test(
      'refused permission stays needsSetup and second request delegates to host settings',
      () async {
        final (c, api, ios) = _createIosVoice(
          permission: 'undetermined',
          speechModel: _model('ready', installed: true),
        );
        ios.onRequestPermission = (current) => 'denied';

        expect(c.iosVoiceReady, isFalse);
        expect(await c.requestVoicePermission(), isTrue);
        expect(c.voiceInput?['permission'], 'denied');
        expect(c.iosVoiceReady, isFalse);

        // Calling again when already denied invokes requestVoicePermission (which
        // opens system settings on iOS) and keeps state unready until granted.
        expect(await c.requestVoicePermission(), isTrue);
        expect(api.calls, [
          'requestVoicePermission:undetermined',
          'requestVoicePermission:denied',
        ]);
        expect(c.iosVoiceReady, isFalse);
      },
    );

    test(
      'deleteSpeechModel calls endVoiceWarmSession strictly before core.deleteSpeechModel',
      () async {
        final (c, api, ios) = _createIosVoice(
          speechModel: _model('ready', installed: true),
          warmUntil: 999999.0,
        );
        api.calls.clear();

        expect(await c.deleteSpeechModel(), isTrue);
        expect(api.calls, ['endVoiceWarmSession', 'deleteSpeechModel']);
        expect(ios.warmUntil, isNull);
        expect(c.voiceInput?['warmUntil'], isNull);
        expect(c.speechModel?.installed, isFalse);
        expect(c.iosVoiceReady, isFalse);
      },
    );

    test(
      'deleteSpeechModel aborts without deleting files when endVoiceWarmSession fails',
      () async {
        final (c, api, ios) = _createIosVoice(
          speechModel: _model('ready', installed: true),
          warmUntil: 999999.0,
        );
        ios.failEndWarmSession = true;
        api.calls.clear();

        expect(await c.deleteSpeechModel(), isFalse);
        expect(api.calls, ['endVoiceWarmSession']);
        expect(c.speechModel?.installed, isTrue);
        expect(c.speechModelError, isNotNull);
      },
    );

    test(
      'status changes while App was in the background are refreshed on resume',
      () async {
        final (c, api, ios) = _createIosVoice(
          enabled: true,
          permission: 'denied',
          fullAccess: false,
          speechModel: _model('ready', installed: true),
        );
        expect(c.iosVoiceReady, isFalse);
        expect(c.iosKeyboardFullAccess, isFalse);

        // Simulate user enabling microphone permission & Full Access in System Settings.
        c.onPause();
        ios
          ..permission = 'granted'
          ..keyboardFullAccess = true
          ..warmUntil = null;
        api.calls.clear();

        final refreshed = Completer<void>();
        void listener() {
          if (!refreshed.isCompleted &&
              c.iosVoiceReady &&
              c.iosKeyboardFullAccess == true) {
            refreshed.complete();
          }
        }

        c.addListener(listener);
        try {
          c.onResume();
          await refreshed.future.timeout(const Duration(seconds: 5));
        } finally {
          c.removeListener(listener);
        }

        expect(api.calls, contains('keyboardStatus'));
        expect(api.calls, contains('voiceStatus'));
        expect(c.iosVoiceReady, isTrue);
        expect(c.voiceInput?['permission'], 'granted');
        expect(c.iosKeyboardFullAccess, isTrue);
      },
    );

    test(
      'a silent server never delays iOS refresh and its late answer changes nothing',
      () async {
        final (c, api, _) = _createIosVoice(
          speechModel: _model('ready', installed: true),
        );
        final gate = api.speechModelRemoteGate = Completer<void>();

        expect(
          await c.refreshState().timeout(const Duration(seconds: 5)),
          isTrue,
        );
        expect(api.calls, contains('speechModelStatus:true'));
        expect(
          await c.refreshVoiceInputStatus().timeout(const Duration(seconds: 5)),
          isTrue,
        );

        expect(await c.deleteSpeechModel(), isTrue);
        expect(c.speechModel?.installed, isFalse);
        gate.complete();
        await pumpEventQueue();
        expect(c.speechModel?.installed, isFalse);
      },
    );
  });

  group('iOS preview, settings list state, search entries, and deep link', () {
    test('previewSpaceVoiceAvailable requires enabled, model, full access, and non-denied permission', () {
      final (c, _, _) = _createIosVoice(
        enabled: true,
        permission: 'granted',
        fullAccess: true,
        speechModel: _model('ready', installed: true),
      );
      expect(c.previewSpaceVoiceAvailable, isTrue);

      // Undetermined permission still offers space mic (matches keyboard contract).
      c.voiceInput = _iosVoiceStatus(permission: 'undetermined');
      expect(c.previewSpaceVoiceAvailable, isTrue);

      // Denied permission hides it.
      c.voiceInput = _iosVoiceStatus(permission: 'denied');
      expect(c.previewSpaceVoiceAvailable, isFalse);

      // Switch off hides it.
      c.voiceInput = _iosVoiceStatus(enabled: false, permission: 'granted');
      expect(c.previewSpaceVoiceAvailable, isFalse);

      // Missing model hides it.
      c.voiceInput = _iosVoiceStatus(enabled: true, permission: 'granted');
      c.speechModel = _model('none');
      expect(c.previewSpaceVoiceAvailable, isFalse);

      // Missing Full Access hides it.
      c.speechModel = _model('ready', installed: true);
      c.iosKeyboardFullAccess = false;
      expect(c.previewSpaceVoiceAvailable, isFalse);
      c.iosKeyboardFullAccess = null;
      expect(c.previewSpaceVoiceAvailable, isFalse);
    });

    testWidgets(
      'PhoneSettings shows iOS voice state in ToolsPage entry',
      (tester) async {
        final c = ViewController(BridgePlatform.ios)
          ..iosKeyboardEnabled = true
          ..iosKeyboardFullAccess = true
          ..voiceInput = _iosVoiceStatus(enabled: true, permission: 'granted')
          ..speechModel = _model('ready', installed: true);
        addTearDown(c.dispose);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.ios,
            home: ListenableBuilder(
              listenable: c,
              builder: (_, _) => SettingsSubPage(
                title: '输入设置',
                children: [PhoneSettings(controller: c)],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final tileFinder = find.byKey(
          const ValueKey('settings-page-${ToolsPage.title}'),
        );
        expect(
          tester.widget<SettingTile>(tileFinder).description,
          contains('语音${AppStrings.ready}'),
        );

        c.iosKeyboardFullAccess = false;
        c.notifyListeners();
        await tester.pump();
        expect(
          tester.widget<SettingTile>(tileFinder).description,
          contains('语音${AppStrings.needsSetup}'),
        );

        c.voiceInput = _iosVoiceStatus(enabled: false);
        c.notifyListeners();
        await tester.pump();
        expect(
          tester.widget<SettingTile>(tileFinder).description,
          contains('语音已关闭'),
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    test('iOS search index includes voice switch, engine, language, and permission', () {
      final c = ViewController(BridgePlatform.ios);
      addTearDown(c.dispose);
      final entries = buildSearchIndex(c);
      final settingNames = entries
          .where((e) => e.group == SearchGroup.setting)
          .map((e) => e.name)
          .toList();

      expect(settingNames, contains(AppStrings.voiceInputEnabled));
      expect(settingNames, contains(AppStrings.voiceEngine));
      expect(settingNames, contains(AppStrings.voiceRecognitionLanguage));
      expect(settingNames, contains(AppStrings.voicePermission));

      final senseVoiceMatches = filterSearchEntries(
        entries,
        'SenseVoice',
        isPhone: true,
        fromSkin: false,
      ).expand((g) => g.entries).map((e) => e.name);
      expect(senseVoiceMatches, contains(AppStrings.voiceInputEnabled));
    });

    testWidgets(
      'keytao://ime/voice opens ToolsPage and reveals voice-section on iOS; keytao://ime/dictate is ignored',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        addTearDown(tester.view.reset);

        final core = SkinCore();
        RustLib.initMock(api: core);
        addTearDown(RustLib.dispose);

        final app = SkinController(BridgePlatform.ios, core)
          ..iosKeyboardEnabled = true
          ..iosKeyboardFullAccess = true
          ..voiceInput = _iosVoiceStatus(enabled: true, permission: 'granted')
          ..speechModel = _model('ready', installed: true);
        addTearDown(app.dispose);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.ios,
            home: AppShell(controller: app),
          ),
        );
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        // keytao://ime/dictate never routes in Dart.
        expect(app.handleLuaActionUrl('keytao://ime/dictate?id=123'), isFalse);
        expect(find.byType(ToolsPage), findsNothing);

        // keytao://ime/voice opens ToolsPage and marks voice-section.
        expect(app.handleLuaActionUrl('keytao://ime/voice'), isTrue);
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(app.activePage, AppPage.settings);
        expect(find.byType(ToolsPage), findsOneWidget);
        expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
        expect(find.text(AppStrings.voiceInputEnabled), findsOneWidget);
        expect(find.text(AppStrings.voiceEngine), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );
  });
}
