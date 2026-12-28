import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show SpeechModelStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/search/search_match.dart';
import 'package:keytao/src/ui/features/settings/settings_page.dart';
import 'package:keytao/src/ui/features/settings/speech_model_widgets.dart';
import 'package:keytao/src/ui/features/settings/switch_keys.dart';
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart' show LeaveGuard, openSubPage;
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeAndroid, FakeCore, deployedLocal;
import 'view_fixture.dart' show linuxStatus, windowsStatus;

const _kDefaultModelBytes = 254208320;

SpeechModelStatusDto _model(
  String kind, {
  int done = 0,
  int total = 0,
  bool installed = false,
  int availableBytes = _kDefaultModelBytes,
}) => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: kind,
  installed: installed,
  done: BigInt.from(done),
  total: BigInt.from(total),
  version: installed ? '2026-06-21-a' : null,
  size: installed ? BigInt.from(availableBytes) : null,
  installedVersion: installed ? '2026-06-21-a' : null,
  installedSize: installed ? BigInt.from(_kDefaultModelBytes) : null,
  availableVersion: kind == 'update' ? '2026-07-01-b' : '2026-06-21-a',
  availableSize: BigInt.from(availableBytes),
);

(AppController, FakeCore) _createController(
  BridgePlatform platform, {
  bool desktopVoiceSupported = true,
  List<String> launchArgs = const [],
  FakeAndroid? android,
}) {
  final api = FakeCore()
    ..desktopVoiceEngine = platform == BridgePlatform.macOs
        ? 'system'
        : 'sensevoice';
  RustLib.initMock(api: api);
  addTearDown(() async {
    await api.events.close();
    RustLib.dispose();
  });
  final c = AppController(
    info: BridgeInfo(
      platform: platform,
      appVersion: 'test',
      userRoot: '/isolated/keytao',
      desktopVoiceSupported: desktopVoiceSupported,
    ),
    launchArgs: launchArgs,
    android: android ?? FakeAndroid(api.calls),
  )
    ..local = deployedLocal
    ..macosIme = const MacosImeStatusDto(
      installed: true,
      appPath: '/Library/Input Methods/KeyTao.app',
      message: '',
    )
    ..windowsIme = windowsStatus()
    ..linuxIme = linuxStatus
    ..uiSettings = const ImeUiSettingsDto(
      colorScheme: UiColorSchemeDto.auto,
      effectiveColorScheme: EffectiveColorSchemeDto.light,
      orientation: PanelOrientationDto.horizontal,
      embeddedComposition: false,
      hideCandidatePanel: false,
      showTrayModeIndicator: true,
      effectiveEmbeddedComposition: false,
      accentColor: '#3B73D9',
      cornerRadius: null,
      backgroundColor: '',
      fontSize: 18,
      themeExists: true,
      message: '',
    );
  if (platform != BridgePlatform.macOs &&
      platform != BridgePlatform.android &&
      platform != BridgePlatform.ios) {
    c.desktopVoiceEngine = 'sensevoice';
  }
  addTearDown(c.dispose);
  return (c, api);
}

Future<void> _pumpDesktopSettings(
  WidgetTester tester,
  AppController controller, {
  Size size = const Size(1280, 960),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: ListenableBuilder(
        listenable: controller,
        builder: (_, _) => InputSettingsPage(controller: controller),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  for (final platform in [
    BridgePlatform.macOs,
    BridgePlatform.windows,
    BridgePlatform.linux,
  ]) {
    testWidgets(
      '${platform.name} voice card renders all model states and platform engine control',
      (tester) async {
        final (c, _) = _createController(platform);
        c.speechModel = _model('none');
        await _pumpDesktopSettings(tester, c);

        expect(find.text(AppStrings.voiceInput), findsOneWidget);
        expect(find.text(AppStrings.voiceHotkey), findsOneWidget);
        expect(find.text(AppStrings.voiceEngine), findsOneWidget);

        // Mac offers chooser between macOS 语音识别 and SenseVoice;
        // Windows and Linux have only SenseVoice and no chooser.
        final engineSelect = find.byKey(
          const ValueKey('desktop-voice-engine-select'),
        );
        if (platform == BridgePlatform.macOs) {
          expect(engineSelect, findsOneWidget);
          expect(find.text(AppStrings.macosVoiceRecognition), findsOneWidget);
        } else {
          expect(engineSelect, findsNothing);
          expect(find.text(senseVoiceEngineName), findsNWidgets(2));
        }

        // State 1: none (not downloaded)
        expect(find.text('普通话、粤语、英、日、韩 · 254 MB'), findsOneWidget);
        expect(find.byKey(const ValueKey('speech-model-download')), findsOneWidget);

        // State 2: downloading with progress and cancel
        c.speechModel = _model(
          'downloading',
          done: 106767494,
          total: _kDefaultModelBytes,
        );
        c.notifyListeners();
        await tester.pump();
        expect(find.text('正在下载 107 / 254 MB'), findsOneWidget);
        expect(find.byKey(const ValueKey('speech-model-cancel')), findsOneWidget);

        // State 3: ready (in use) with delete button
        c.speechModel = _model('ready', installed: true);
        c.notifyListeners();
        await tester.pump();
        expect(find.text('已下载 · 254 MB'), findsOneWidget);
        expect(find.byKey(const ValueKey('speech-model-delete')), findsOneWidget);
        expect(find.byKey(const ValueKey('speech-model-update')), findsNothing);

        // State 4: update available with update + delete buttons
        c.speechModel = _model(
          'update',
          installed: true,
          availableBytes: 270000000,
        );
        c.notifyListeners();
        await tester.pump();
        expect(find.text('有新版本 · 270 MB'), findsOneWidget);
        expect(find.byKey(const ValueKey('speech-model-update')), findsOneWidget);
        expect(find.byKey(const ValueKey('speech-model-delete')), findsOneWidget);
      },
    );
  }

  testWidgets(
    'Mac choosing SenseVoice without model offers download and selects it when done; deleting returns to system via real AppController',
    (tester) async {
      final (c, api) = _createController(BridgePlatform.macOs);
      c.speechModel = _model('none');
      api.speechModelStatus = _model('none');
      await _pumpDesktopSettings(tester, c);

      final engineSelect = find.byKey(
        const ValueKey('desktop-voice-engine-select'),
      );
      final menuSenseVoice = find.ancestor(
        of: find.text(senseVoiceEngineName),
        matching: find.byType(Pressable),
      );
      await _tapVisible(tester, engineSelect);
      expect(menuSenseVoice, findsOneWidget);
      await tester.tap(menuSenseVoice);
      await tester.pumpAndSettle();

      // Download confirmation dialog appears; cancelling keeps macOS 语音识别.
      expect(find.text('下载 SenseVoice 模型？'), findsOneWidget);
      expect(find.text('大小 254 MB，下载后不联网也能用。'), findsOneWidget);
      await _tapVisible(tester, find.text(AppStrings.cancel));
      expect(api.calls.where((call) => call == 'downloadSpeechModel'), isEmpty);
      expect(c.desktopVoiceEngine, 'system');

      // Choose SenseVoice again and confirm download.
      await _tapVisible(tester, engineSelect);
      expect(menuSenseVoice, findsOneWidget);
      await tester.tap(menuSenseVoice);
      await tester.pumpAndSettle();
      final downloadGate = Completer<SpeechModelStatusDto>();
      api.speechModelDownloadGate = downloadGate;
      await _tapVisible(tester, find.text(AppStrings.download).last);
      expect(
        api.calls.where((call) => call == 'downloadSpeechModel'),
        hasLength(1),
      );
      expect(c.speechModelBusy, isTrue);
      expect(c.desktopVoiceEngine, 'system');
      expect(find.byKey(const ValueKey('speech-model-cancel')), findsOneWidget);

      // Completing download switches engine to SenseVoice through real AppController.
      downloadGate.complete(_model('ready', installed: true));
      await tester.pumpAndSettle();
      expect(c.desktopVoiceEngine, 'sensevoice');
      expect(api.calls, contains('setDesktopVoiceEngine:sensevoice'));

      // Deleting model while SenseVoice is active returns Mac to system through real AppController.
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('speech-model-delete')),
      );
      expect(
        api.calls.where((call) => call == 'deleteSpeechModel'),
        hasLength(1),
      );
      expect(c.desktopVoiceEngine, 'system');
      expect(api.calls, contains('setDesktopVoiceEngine:system'));
    },
  );

  testWidgets('Windows 7 hides desktop voice card and search entries', (
    tester,
  ) async {
    final (c, _) = _createController(
      BridgePlatform.windows,
      desktopVoiceSupported: false,
    );
    await _pumpDesktopSettings(tester, c);

    expect(find.text(AppStrings.voiceInput), findsNothing);
    expect(find.text(AppStrings.voiceHotkey), findsNothing);
    expect(find.text(AppStrings.voiceEngine), findsNothing);

    final index = buildSearchIndex(c);
    for (final query in ['语音输入', '语音快捷键', '语音引擎']) {
      expect(
        index.where((entry) => matchesSearch(query, entry.keywords)),
        isEmpty,
        reason: 'Win7 should hide $query',
      );
    }
  });

  testWidgets(
    'voice shortcut recorder reports conflicts with contract precedence and saves custom/disabled keys via real AppController',
    (tester) async {
      final (c, api) = _createController(BridgePlatform.macOs);
      c
        ..desktopSchemaSwitcherHotkeys = const ['F4']
        ..desktopAiAssistantHotkey = 'Control+Alt+a'
        ..desktopVoiceHotkey = 'Control+Alt+r';
      await _pumpDesktopSettings(tester, c);

      // Voice recorder rejects AI shortcut conflict and switcher conflict.
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('voice-hotkey-record-button')),
      );
      expect(find.text('录制语音快捷键'), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.text('已用于「AI 润色与翻译」'), findsOneWidget);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.f4);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.f4);
      await tester.pump();
      expect(find.text('已用于「方案选单快捷键」'), findsOneWidget);

      // Free chord Control+Alt+v succeeds and refreshes AI shortcuts via real AppController.
      api.onSetDesktopVoiceHotkey = (_) {
        api.desktopAiLivePolishHotkey = 'Control+Alt+p';
      };
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await _tapVisible(tester, find.text('确定'));
      expect(api.calls, contains('setDesktopVoiceHotkey:Control+Alt+v'));
      expect(api.calls, contains('getDesktopAiShortcuts'));
      expect(c.desktopVoiceHotkey, 'Control+Alt+v');

      // AI shortcut recorder rejects the active voice shortcut.
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('ai-assistant-hotkey-record-button')),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.text('已用于「语音输入」'), findsOneWidget);
      await _tapVisible(tester, find.text('取消'));

      // Disabling via recorder returns 'disabled'.
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('voice-hotkey-record-button')),
      );
      await _tapVisible(tester, find.text('禁用'));
      expect(api.calls, contains('setDesktopVoiceHotkey:disabled'));
      expect(c.desktopVoiceHotkey, 'disabled');
    },
  );

  test('buildShortcutConflicts enforces switcher > english > AI > voice precedence', () {
    final map = buildShortcutConflicts(
      englishSwitchKey: 'Control+Alt+e',
      schemaEnglishSwitchKeys: const [],
      switcherHotkey: 'F4',
      schemaSwitcherHotkeys: const [],
      includeAiShortcuts: true,
      aiAssistantHotkey: 'F4',
      aiLiveTranslateHotkey: 'Control+Alt+e',
      aiLivePolishHotkey: 'Control+Alt+p',
      voiceHotkey: 'Control+Alt+p',
    );
    expect(map['F4'], '方案选单快捷键');
    expect(map['Control+Alt+e'], '切换中英键');
    expect(map['Control+Alt+p'], '边输边润色');

    final voiceWinsFree = buildShortcutConflicts(
      englishSwitchKey: 'Shift_L',
      schemaEnglishSwitchKeys: const [],
      switcherHotkey: 'F4',
      schemaSwitcherHotkeys: const [],
      includeAiShortcuts: true,
      aiAssistantHotkey: 'Control+Alt+a',
      aiLiveTranslateHotkey: 'Control+Alt+t',
      aiLivePolishHotkey: 'Control+Alt+p',
      voiceHotkey: 'Control+Alt+r',
    );
    expect(voiceWinsFree['Control+Alt+r'], '语音输入');
  });

  testWidgets('keytao://ime/voice opens desktop card from any page and refuses malformed links', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);

    final (c, _) = _createController(BridgePlatform.macOs);
    c.activePage = AppPage.input;
    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pumpAndSettle();

    // Malformed forms are strictly refused.
    for (final bad in [
      'keytao://ime/voice/',
      'keytao://ime/voice?x=1',
      'keytao://ime/voice#top',
      'keytao://ime/voice/sub',
      'KEYTAO://ime/voice',
      'keytao://IME/voice',
      'keytao://ime/VOICE',
      ' keytao://ime/voice',
      'keytao://ime/voice ',
      'keytao://other/voice',
      'https://ime/voice',
    ]) {
      expect(c.handleLuaActionUrl(bad), isFalse, reason: bad);
    }
    expect(c.activePage, AppPage.input);

    // Exact link from another page switches to InputSettingsPage and marks voice card.
    expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(c.activePage, AppPage.settings);
    expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
    await tester.pumpAndSettle();

    // Open an unrelated sub-page, then trigger keytao://ime/voice again.
    openSubPage(
      tester.element(find.byType(AppShell)),
      c,
      (_) => const PageScaffold(title: 'Other', children: [Text('OtherSub')]),
    );
    await tester.pumpAndSettle();
    expect(find.text('OtherSub'), findsOneWidget);

    expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('OtherSub'), findsNothing);
    expect(c.activePage, AppPage.settings);
    expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('keytao://ime/voice asks once about unsaved work and is over after a no', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);

    final (c, _) = _createController(BridgePlatform.linux);
    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pump();
    await c.connectEvents();
    await tester.pumpAndSettle();
    var asked = 0;
    var answer = false;
    openSubPage(
      tester.element(find.byType(AppShell)),
      c,
      (_) => LeaveGuard(
        dirty: () => true,
        ask: () async {
          asked++;
          return answer;
        },
        child: const PageScaffold(title: 'Edit', children: [Text('Unsaved')]),
      ),
    );
    await tester.pumpAndSettle();

    expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(asked, 1);
    expect(c.hasPendingRoute, isFalse);
    expect(find.text('Unsaved'), findsOneWidget);
    expect(c.activePage, AppPage.input);

    answer = true;
    expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(asked, 2);
    expect(find.text('Unsaved'), findsNothing);
    expect(c.activePage, AppPage.settings);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('keytao://ime/voice in launchArgs opens desktop voice card on cold start', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);

    final (c, _) = _createController(BridgePlatform.linux);
    await tester.pumpWidget(
      KeyTaoApp(
        controller: c,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pump();
    await c.connectEvents(args: const ['keytao://ime/voice']);
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(c.activePage, AppPage.settings);
    expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'keytao://ime/voice dismisses open dialog on desktop and waits when barrierDismissible is false or PopScope blocks',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final (c, _) = _createController(BridgePlatform.macOs);
      c.activePage = AppPage.input;
      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Dismissible dialog closes like Escape/back and opens voice card.
      final shellContext = tester.element(find.byType(AppShell));
      unawaited(
        showAppDialog<void>(
          shellContext,
          builder: (_) => const DialogPane(
            title: 'DismissibleDialog',
            child: Text('Can be closed'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('DismissibleDialog'), findsOneWidget);

      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('DismissibleDialog'), findsNothing);
      expect(c.activePage, AppPage.settings);
      expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
      await tester.pumpAndSettle();

      // 2. Non-dismissible dialog (barrierDismissible: false) blocks until it closes.
      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      late BuildContext blockingContext;
      unawaited(
        showAppDialog<void>(
          tester.element(find.byType(AppShell)),
          dismissible: false,
          builder: (ctx) {
            blockingContext = ctx;
            return const DialogPane(
              title: 'BusyWorkDialog',
              child: Text('Running work'),
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('BusyWorkDialog'), findsOneWidget);

      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('BusyWorkDialog'), findsOneWidget);
      expect(c.activePage, AppPage.input);

      Navigator.of(blockingContext).pop();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('BusyWorkDialog'), findsNothing);
      expect(c.activePage, AppPage.settings);
      expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
      await tester.pumpAndSettle();

      // 3. PopScope(canPop: false) dialog also makes the link wait until closed.
      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      late BuildContext lockedContext;
      unawaited(
        showAppDialog<void>(
          tester.element(find.byType(AppShell)),
          dismissible: true,
          builder: (ctx) {
            lockedContext = ctx;
            return const PopScope(
              canPop: false,
              child: DialogPane(
                title: 'PopBlockedDialog',
                child: Text('Do not interrupt'),
              ),
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('PopBlockedDialog'), findsOneWidget);

      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('PopBlockedDialog'), findsOneWidget);
      expect(c.activePage, AppPage.input);

      Navigator.of(lockedContext).pop();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('PopBlockedDialog'), findsNothing);
      expect(c.activePage, AppPage.settings);
      expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'keytao://ime/voice on phone closes open modal dialog without leaving an orphan when backing out of ToolsPage',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);

      final calls = <String>[];
      final android = FakeAndroid(calls);
      final (c, _) = _createController(
        BridgePlatform.android,
        android: android,
      );
      c
        ..activePage = AppPage.input
        ..voiceInput = const {
          'enabled': true,
          'ready': true,
          'engineInstalled': true,
          'engineSelected': true,
          'permissionGranted': true,
        };
      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      // Open a dismissible phone bottom sheet on InputPage.
      unawaited(
        showAppDialog<void>(
          tester.element(find.byType(AppShell)),
          builder: (_) => const DialogPane(
            title: 'PhoneSheet',
            child: Text('Temporary sheet'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('PhoneSheet'), findsOneWidget);

      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('PhoneSheet'), findsNothing);
      expect(c.activePage, AppPage.settings);
      expect(find.byType(ToolsPage), findsOneWidget);
      expect(find.text(AppStrings.voiceInput), findsOneWidget);
      await tester.pumpAndSettle();

      // Backing out of ToolsPage must NOT resurface the dismissed sheet.
      Navigator.of(tester.element(find.byType(ToolsPage))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(ToolsPage), findsNothing);
      expect(find.text('PhoneSheet'), findsNothing);
      expect(c.activePage, AppPage.settings);

      // Non-dismissible phone sheet makes the link wait until it closes, then opens ToolsPage cleanly.
      c.selectPage(AppPage.input);
      await tester.pumpAndSettle();
      late BuildContext busySheetCtx;
      unawaited(
        showAppDialog<void>(
          tester.element(find.byType(AppShell)),
          dismissible: false,
          builder: (ctx) {
            busySheetCtx = ctx;
            return const DialogPane(
              title: 'BusyPhoneSheet',
              child: Text('Work running'),
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('BusyPhoneSheet'), findsOneWidget);

      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('BusyPhoneSheet'), findsOneWidget);
      expect(find.byType(ToolsPage), findsNothing);

      Navigator.of(busySheetCtx).pop();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('BusyPhoneSheet'), findsNothing);
      expect(find.byType(ToolsPage), findsOneWidget);
      expect(c.activePage, AppPage.settings);
      await tester.pumpAndSettle();

      Navigator.of(tester.element(find.byType(ToolsPage))).pop();
      await tester.pumpAndSettle();
      expect(find.text('BusyPhoneSheet'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'first start on phone keeps keytao://ime/voice pending while _completed is unknown and during OnboardingPage, then opens ToolsPage once',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);

      final calls = <String>[];
      final android = FakeAndroid(calls);
      final (c, _) = _createController(
        BridgePlatform.android,
        android: android,
      );
      c
        ..activePage = AppPage.input
        ..voiceInput = const {
          'enabled': true,
          'ready': true,
          'engineInstalled': true,
          'engineSelected': true,
          'permissionGranted': true,
        };
      // Cold first-start: initialOnboarding is null (_completed is unknown).
      await tester.pumpWidget(KeyTaoApp(controller: c));
      await tester.pump();

      // Voice link arrives before onboarding status is known -> stays pending, must NOT push ToolsPage.
      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(ToolsPage), findsNothing);
      expect(c.hasPendingRoute, isTrue);

      // Onboarding status resolves as not completed -> OnboardingPage mounts cleanly on top.
      c.initialOnboardingCompleted = false;
      c.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingPage), findsOneWidget);
      expect(find.byType(ToolsPage), findsNothing);
      expect(c.hasPendingRoute, isTrue);

      // Finish onboarding -> pending voice route carries out once.
      tester.widget<OnboardingPage>(find.byType(OnboardingPage)).onFinished();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.byType(OnboardingPage), findsNothing);
      expect(c.activePage, AppPage.settings);
      expect(find.byType(ToolsPage), findsOneWidget);
      expect(c.hasPendingRoute, isFalse);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'first start on desktop keeps route pending across onboarding and replaces older pending route with newer one',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final (c, _) = _createController(BridgePlatform.macOs);
      c.activePage = AppPage.input;

      // Case A: voice link arrives while _completed is unknown, then onboarding shows and finishes -> voice card.
      await tester.pumpWidget(KeyTaoApp(controller: c));
      await tester.pump();
      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(c.activePage, AppPage.input);
      expect(c.hasPendingRoute, isTrue);

      c.initialOnboardingCompleted = false;
      c.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingPage), findsOneWidget);

      // Older pending voice route is replaced by newer keytao://ime/ai route during onboarding.
      expect(c.handleLuaActionUrl('keytao://ime/ai'), isTrue);
      await tester.pump();
      expect(c.pendingRoute?.kind, PendingAppRouteKind.page);
      expect(c.pendingRoute?.page, AppPage.ai);

      tester.widget<OnboardingPage>(find.byType(OnboardingPage)).onFinished();
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingPage), findsNothing);
      expect(c.activePage, AppPage.ai);
      expect(c.hasPendingRoute, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'first start on desktop replaces earlier page route with newer keytao://ime/voice during onboarding',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.reset);

      final (c, _) = _createController(BridgePlatform.macOs);
      c.activePage = AppPage.input;
      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: false),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingPage), findsOneWidget);

      expect(c.handleLuaActionUrl('keytao://ime/ai'), isTrue);
      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      tester.widget<OnboardingPage>(find.byType(OnboardingPage)).onFinished();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(c.activePage, AppPage.settings);
      expect(find.byKey(const ValueKey('search-mark-active')), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final platform in [
    BridgePlatform.macOs,
    BridgePlatform.windows,
    BridgePlatform.linux,
  ]) {
    test('${platform.name} search matches 语音输入, 语音快捷键, and 语音引擎', () {
      final (c, _) = _createController(platform);
      final index = buildSearchIndex(c);
      for (final query in ['语音输入', '语音快捷键', '语音引擎']) {
        final results = index
            .where((entry) => matchesSearch(query, entry.keywords))
            .toList();
        expect(
          results,
          isNotEmpty,
          reason: '$platform search missing $query',
        );
        expect(
          results.any((entry) => entry.path == '输入设置 › 语音输入'),
          isTrue,
          reason: '$platform search $query -> ${results.map((e) => e.name)}',
        );
      }
    });
  }

  test(
    'saving desktop voice hotkey and engine never writes synced scheme preferences',
    () async {
      final (c, api) = _createController(BridgePlatform.macOs);
      expect(await c.saveDesktopVoiceHotkey('Control+Alt+v'), isTrue);
      expect(c.desktopVoiceHotkey, 'Control+Alt+v');
      expect(await c.saveDesktopVoiceEngine('sensevoice'), isTrue);
      expect(c.desktopVoiceEngine, 'sensevoice');
      expect(
        api.calls.where((call) => call.contains('sync')),
        isEmpty,
      );
    },
  );
}
