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
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/search/search_match.dart';
import 'package:keytao/src/ui/features/settings/settings_page.dart';
import 'package:keytao/src/ui/features/settings/speech_model_widgets.dart';
import 'package:keytao/src/ui/features/settings/switch_keys.dart';
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart' show openSubPage;
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore;
import 'view_fixture.dart';

class _DesktopVoiceController extends ViewController {
  _DesktopVoiceController(
    super.platform, {
    bool desktopVoiceSupported = true,
  }) : _supported = desktopVoiceSupported;

  final bool _supported;
  final savedHotkeys = <String>[];
  final savedEngines = <String>[];
  int downloadCalls = 0;
  int cancelCalls = 0;
  int deleteCalls = 0;
  Completer<bool>? pendingDownload;
  bool downloadSucceeds = true;
  BigInt manifestSize = BigInt.from(254208320);

  @override
  bool get supportsDesktopVoice => !isMobile && _supported;

  @override
  Future<bool> saveDesktopVoiceHotkey(String value) async {
    savedHotkeys.add(value);
    desktopVoiceHotkey = value;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> saveDesktopVoiceEngine(String engine) async {
    savedEngines.add(engine);
    desktopVoiceEngine = engine;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> downloadSpeechModel({bool selectWhenDone = false}) async {
    downloadCalls++;
    speechModelBusy = true;
    speechModel = SpeechModelStatusDto(
      id: 'sensevoice-small',
      kind: 'downloading',
      installed: speechModel?.installed ?? false,
      done: BigInt.from(106767494),
      total: manifestSize,
      availableSize: manifestSize,
      installedSize: speechModel?.installedSize,
    );
    notifyListeners();

    final ok = pendingDownload != null
        ? await pendingDownload!.future
        : downloadSucceeds;
    speechModelBusy = false;
    if (ok) {
      speechModel = SpeechModelStatusDto(
        id: 'sensevoice-small',
        kind: 'ready',
        installed: true,
        done: BigInt.zero,
        total: BigInt.zero,
        version: '2026-06-21-test',
        size: manifestSize,
        installedVersion: '2026-06-21-test',
        installedSize: manifestSize,
        availableVersion: '2026-06-21-test',
        availableSize: manifestSize,
      );
      if (selectWhenDone) {
        await saveDesktopVoiceEngine('sensevoice');
      } else {
        notifyListeners();
      }
    } else {
      speechModel = SpeechModelStatusDto(
        id: 'sensevoice-small',
        kind: 'none',
        installed: false,
        done: BigInt.zero,
        total: BigInt.zero,
        availableSize: manifestSize,
      );
      notifyListeners();
    }
    return ok;
  }

  @override
  Future<void> cancelSpeechModelDownload() async {
    cancelCalls++;
    pendingDownload?.complete(false);
    pendingDownload = null;
  }

  @override
  Future<bool> deleteSpeechModel() async {
    deleteCalls++;
    final wasSenseVoice = desktopVoiceEngine == 'sensevoice';
    speechModel = SpeechModelStatusDto(
      id: 'sensevoice-small',
      kind: 'none',
      installed: false,
      done: BigInt.zero,
      total: BigInt.zero,
      availableSize: manifestSize,
    );
    if (info.platform == BridgePlatform.macOs && wasSenseVoice) {
      await saveDesktopVoiceEngine('system');
    } else {
      notifyListeners();
    }
    return true;
  }
}

SpeechModelStatusDto _model(
  String kind, {
  int done = 0,
  int total = 0,
  bool installed = false,
  int availableBytes = 254208320,
}) => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: kind,
  installed: installed,
  done: BigInt.from(done),
  total: BigInt.from(total),
  version: installed ? '2026-06-21-a' : null,
  size: installed ? BigInt.from(availableBytes) : null,
  installedVersion: installed ? '2026-06-21-a' : null,
  installedSize: installed ? BigInt.from(254208320) : null,
  availableVersion: kind == 'update' ? '2026-07-01-b' : '2026-06-21-a',
  availableSize: BigInt.from(availableBytes),
);

Future<void> _pumpDesktopSettings(
  WidgetTester tester,
  _DesktopVoiceController controller, {
  Size size = const Size(1280, 960),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  addTearDown(controller.dispose);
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
        final c = _DesktopVoiceController(platform)
          ..speechModel = _model('none');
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
          total: 254208320,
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
    'Mac choosing SenseVoice without model offers download and selects it when done; deleting returns to system',
    (tester) async {
      final c = _DesktopVoiceController(BridgePlatform.macOs)
        ..speechModel = _model('none');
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
      expect(c.downloadCalls, 0);
      expect(c.desktopVoiceEngine, 'system');

      // Choose SenseVoice again and confirm download.
      await _tapVisible(tester, engineSelect);
      expect(menuSenseVoice, findsOneWidget);
      await tester.tap(menuSenseVoice);
      await tester.pumpAndSettle();
      c.pendingDownload = Completer<bool>();
      await _tapVisible(tester, find.text(AppStrings.download).last);
      expect(c.downloadCalls, 1);
      expect(c.desktopVoiceEngine, 'system');
      expect(find.byKey(const ValueKey('speech-model-cancel')), findsOneWidget);

      // Completing download switches engine to SenseVoice.
      c.pendingDownload!.complete(true);
      await tester.pumpAndSettle();
      expect(c.desktopVoiceEngine, 'sensevoice');
      expect(c.savedEngines, ['sensevoice']);

      // Deleting model while SenseVoice is active returns Mac to system.
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('speech-model-delete')),
      );
      expect(c.deleteCalls, 1);
      expect(c.desktopVoiceEngine, 'system');
      expect(c.savedEngines, ['sensevoice', 'system']);
    },
  );

  testWidgets('Windows 7 hides desktop voice card and search entries', (
    tester,
  ) async {
    final c = _DesktopVoiceController(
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
    'voice shortcut recorder reports conflicts with contract precedence and saves custom/disabled keys',
    (tester) async {
      final c = _DesktopVoiceController(BridgePlatform.macOs)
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

      // Free chord Control+Alt+v succeeds.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await _tapVisible(tester, find.text('确定'));
      expect(c.savedHotkeys, ['Control+Alt+v']);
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
      expect(c.savedHotkeys.last, 'disabled');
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

    final c = _DesktopVoiceController(BridgePlatform.macOs)
      ..activePage = AppPage.input;
    addTearDown(c.dispose);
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

  testWidgets('keytao://ime/voice in launchArgs opens desktop voice card on cold start', (
    tester,
  ) async {
    final api = FakeCore();
    RustLib.initMock(api: api);
    addTearDown(() async {
      await api.events.close();
      RustLib.dispose();
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);

    final c = _DesktopVoiceController(BridgePlatform.linux);
    addTearDown(c.dispose);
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
    'keytao://ime/voice opens phone voice page (ToolsPage) from another page',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.reset);

      final c = ViewController(BridgePlatform.android)
        ..activePage = AppPage.input
        ..voiceInput = const {
          'enabled': true,
          'ready': true,
          'engineInstalled': true,
          'engineSelected': true,
          'permissionGranted': true,
        };
      addTearDown(c.dispose);
      await tester.pumpWidget(
        KeyTaoApp(
          controller: c,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      expect(c.handleLuaActionUrl('keytao://ime/voice'), isTrue);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(c.activePage, AppPage.settings);
      expect(find.byType(ToolsPage), findsOneWidget);
      expect(find.text(AppStrings.voiceInput), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  for (final platform in [
    BridgePlatform.macOs,
    BridgePlatform.windows,
    BridgePlatform.linux,
  ]) {
    test('${platform.name} search matches 语音输入, 语音快捷键, and 语音引擎', () {
      final c = _DesktopVoiceController(platform);
      addTearDown(c.dispose);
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
      final api = FakeCore();
      RustLib.initMock(api: api);
      addTearDown(() async {
        await api.events.close();
        RustLib.dispose();
      });
      final c = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
      );
      addTearDown(c.dispose);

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
