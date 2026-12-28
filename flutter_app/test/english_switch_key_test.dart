import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/strings.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase.dart';
import 'package:keytao/src/ui/features/onboarding/ai_setup_guide.dart';
import 'package:keytao/src/ui/features/settings/desktop_settings.dart';
import 'package:keytao/src/ui/features/settings/key_recorder.dart';
import 'package:keytao/src/ui/features/settings/settings_page.dart';
import 'package:keytao/src/ui/features/settings/switch_keys.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeCore, deployedLocal;
import 'view_fixture.dart';

class _SwitchKeyController extends ViewController {
  _SwitchKeyController(super.platform);

  final List<String> savedSwitchKeys = [];
  final List<String> savedSwitcherHotkeys = [];
  final List<(String, String)> savedAiShortcuts = [];

  @override
  Future<bool> saveDesktopEnglishSwitchKey(String value) async {
    desktopEnglishSwitchKey = value;
    savedSwitchKeys.add(value);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> saveDesktopSwitcherHotkey(String value) async {
    desktopSwitcherHotkey = value;
    savedSwitcherHotkeys.add(value);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> saveDesktopAiShortcut(String action, String value) async {
    switch (action) {
      case 'assistant':
        desktopAiAssistantHotkey = value;
      case 'live_translate':
        desktopAiLiveTranslateHotkey = value;
      case 'live_polish':
        desktopAiLivePolishHotkey = value;
    }
    savedAiShortcuts.add((action, value));
    notifyListeners();
    return true;
  }
}

void main() {
  test('englishSwitchKeyLabel formats presets and custom combos per platform', () {
    expect(englishSwitchKeyLabel('schema', isMacOs: true), '跟随方案');
    expect(englishSwitchKeyLabel('Shift_L', isMacOs: true), '左 Shift');
    expect(englishSwitchKeyLabel('Alt_L', isMacOs: true), '左 Option');
    expect(englishSwitchKeyLabel('Alt_L', isMacOs: false), '左 Alt');
    expect(
      englishSwitchKeyLabel('Control+space', isMacOs: true),
      'Ctrl + Space',
    );
    expect(
      englishSwitchKeyLabel('Alt+grave', isMacOs: true),
      'Option + `',
    );
    expect(
      englishSwitchKeyLabel('Alt+grave', isMacOs: false),
      'Alt + `',
    );
    expect(
      englishSwitchKeyPresets(isMacOs: true).containsKey('Caps_Lock'),
      isFalse,
    );
    expect(
      englishSwitchKeyPresets(isMacOs: false).containsKey('Caps_Lock'),
      isTrue,
    );
    expect(
      formatSchemaEnglishSwitchKeys(
        ['Shift_R', 'Control_L', 'Control_R'],
        isMacOs: true,
      ),
      '右 Shift / 左右 Control',
    );
    expect(
      formatSchemaEnglishSwitchKeys(['Shift_L', 'Shift_R'], isMacOs: true),
      '左右 Shift',
    );
    expect(
      englishSwitchKeyLabel(
        'schema',
        isMacOs: true,
        schemaKeys: ['Shift_R', 'Control_L', 'Control_R'],
      ),
      '跟随方案（右 Shift / 左右 Control）',
    );
  });

  testWidgets('desktop input page shows schema switch key by default and records custom key', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final controller = _SwitchKeyController(BridgePlatform.macOs)
      ..desktopSchemaEnglishSwitchKeys = const [
        'Shift_R',
        'Control_L',
        'Control_R',
      ];
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: FScaffold(
          child: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => InputSettingsPage(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(AppStrings.englishSwitchKey), findsOneWidget);
    expect(find.text('方案默认：右 Shift / 左右 Control'), findsOneWidget);
    final recordButton = find.byKey(
      const ValueKey('english-switch-key-record-button'),
    );
    expect(recordButton, findsOneWidget);

    await tester.ensureVisible(recordButton);
    await tester.pump();
    await tester.tap(recordButton);
    await tester.pumpAndSettle();

    expect(find.text('录制切换中英键'), findsOneWidget);

    // Tap Left Shift to capture Shift_L.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(find.bySemanticsLabel('左 Shift'), findsWidgets);

    // Press Control+Space to capture combo.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.bySemanticsLabel('Ctrl + Space'), findsOneWidget);

    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(controller.desktopEnglishSwitchKey, 'Control+space');
    expect(controller.savedSwitchKeys, ['Control+space']);
    expect(find.text('Ctrl + Space'), findsOneWidget);
    expect(find.text('方案默认：右 Shift / 左右 Control'), findsOneWidget);
  });

  testWidgets('mobile input page omits desktop switch key selector', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final controller = _SwitchKeyController(BridgePlatform.android);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: FScaffold(
          child: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => InputSettingsPage(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(AppStrings.englishSwitchKey), findsNothing);
    expect(
      find.byKey(const ValueKey('english-switch-key-record-button')),
      findsNothing,
    );
    expect(find.text(AppStrings.switcherHotkey), findsNothing);
    expect(
      find.byKey(const ValueKey('switcher-hotkey-record-button')),
      findsNothing,
    );
  });

  test('switcherHotkeyLabel formats schema, disabled, and custom combos', () {
    expect(
      switcherHotkeyLabel(
        'schema',
        isMacOs: false,
        schemaKeys: const ['F4', 'Control+grave'],
      ),
      '跟随方案（F4 / Ctrl + `）',
    );
    expect(switcherHotkeyLabel('disabled', isMacOs: false), '禁用');
    expect(switcherHotkeyLabel('F4', isMacOs: false), 'F4');
    expect(
      switcherHotkeyLabel('Control+grave', isMacOs: false),
      'Ctrl + `',
    );
    expect(
      formatSchemaSwitcherHotkeys(const [], isMacOs: false),
      '禁用',
    );
  });

  testWidgets('desktop input page can disable or record custom switcher hotkey', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final controller = _SwitchKeyController(BridgePlatform.windows)
      ..desktopSchemaSwitcherHotkeys = const ['F4', 'Control+grave'];
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: controller.info.platform,
        home: FScaffold(
          child: ListenableBuilder(
            listenable: controller,
            builder: (_, _) => InputSettingsPage(controller: controller),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(AppStrings.switcherHotkey), findsOneWidget);
    expect(find.text('方案默认：F4 / Ctrl + `'), findsOneWidget);

    final recordButton = find.byKey(
      const ValueKey('switcher-hotkey-record-button'),
    );
    await tester.ensureVisible(recordButton);
    await tester.pump();
    await tester.tap(recordButton);
    await tester.pumpAndSettle();

    expect(find.text('录制方案选单快捷键'), findsOneWidget);
    await tester.tap(find.text('禁用'));
    await tester.pumpAndSettle();

    expect(controller.desktopSwitcherHotkey, 'disabled');
    expect(controller.savedSwitcherHotkeys, ['disabled']);
    expect(find.text('禁用'), findsOneWidget);
    expect(find.text('方案默认：F4 / Ctrl + `'), findsOneWidget);

    await tester.tap(recordButton);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.backquote);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.backquote);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.bySemanticsLabel('Ctrl + `'), findsWidgets);

    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(controller.desktopSwitcherHotkey, 'Control+grave');
    expect(controller.savedSwitcherHotkeys, ['disabled', 'Control+grave']);
    expect(find.text('Ctrl + `'), findsOneWidget);
    expect(find.text('方案默认：F4 / Ctrl + `'), findsOneWidget);
  });

  testWidgets('the recorder refuses keys it cannot use and lets Tab and '
      'Escape through', (tester) async {
    late BuildContext page;
    final results = <String?>[];
    Future<void> open(
      Future<String?> Function(
        BuildContext context, {
        required String currentKey,
        required bool isMacOs,
      })
      dialog, {
      bool isMacOs = false,
    }) async {
      dialog(page, currentKey: 'schema', isMacOs: isMacOs).then(results.add);
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.windows,
        home: Builder(
          builder: (context) {
            page = context;
            return const SizedBox.expand();
          },
        ),
      ),
    );
    Future<void> expectHint(LogicalKeyboardKey key, String hint) async {
      await tester.sendKeyEvent(key);
      await tester.pump();
      expect(find.text(hint), findsOneWidget);
    }

    await open(showEnglishSwitchKeyDialog, isMacOs: true);
    await expectHint(
      LogicalKeyboardKey.capsLock,
      'macOS 下 Caps Lock 由系统输入法切换管理，请选择其它按键',
    );
    await expectHint(LogicalKeyboardKey.metaLeft, '不支持 Command / Win 系统保留键');
    await expectHint(
      LogicalKeyboardKey.keyA,
      '请轻按单个修饰键，或使用 Ctrl / Option 组合键、Shift+空格、F1–F12',
    );
    // Moving on with Shift+Tab, or with a tap, does not wait for the Shift.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    final recorder = FocusManager.instance.primaryFocus!;
    for (final leave in [
      () => tester.sendKeyEvent(LogicalKeyboardKey.tab),
      () async => recorder.unfocus(),
    ]) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(find.text('松开以确认 左 Shift'), findsOneWidget);
      await leave();
      await tester.pump();
      expect(find.text('松开以确认 左 Shift'), findsNothing);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(find.bySemanticsLabel('Ctrl + Space'), findsOneWidget);
      recorder.requestFocus();
      await tester.pump();
    }
    // Tab moves on to the buttons, and Escape closes.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus!.debugLabel, isNot('key recorder'));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('录制切换中英键'), findsNothing);
    expect(results, [null]);

    await open(showSwitcherHotkeyDialog);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await expectHint(LogicalKeyboardKey.f4, '不支持系统保留快捷键');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.f4);
    await tester.pump();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(results, [null, 'F4']);
  });

  testWidgets(
    'AI shortcut rows show on macOS, Windows and Linux with platform names, reset, disable and conflict checks',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      // macOS renders the three AI shortcut rows using Option naming, recorder, reset, disable, and conflict text.
      final mac = _SwitchKeyController(BridgePlatform.macOs)
        ..desktopSwitcherHotkey = 'F8'
        ..desktopEnglishSwitchKey = 'Control+Alt+e';
      addTearDown(mac.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: mac.info.platform,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: mac,
              builder: (_, _) => InputSettingsPage(controller: mac),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('AI 润色与翻译'), findsOneWidget);
      expect(find.text('边输边译'), findsOneWidget);
      expect(find.text('边输边润色'), findsOneWidget);
      expect(find.text('Ctrl + Option + A'), findsOneWidget);
      expect(find.text('Ctrl + Option + T'), findsOneWidget);
      expect(find.text('Ctrl + Option + P'), findsOneWidget);

      final macRecord = find.byKey(
        const ValueKey('ai-assistant-hotkey-record-button'),
      );
      await tester.ensureVisible(macRecord);
      await tester.pump();
      await tester.tap(macRecord);
      await tester.pumpAndSettle();
      expect(find.textContaining('Ctrl+Option+A'), findsOneWidget);

      // Conflict with another AI action (Control+Option+T = 边输边译).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.text('已用于「边输边译」'), findsOneWidget);

      // Conflict with switcher hotkey (F8).
      await tester.sendKeyEvent(LogicalKeyboardKey.f8);
      await tester.pump();
      expect(find.text('已用于「方案选单快捷键」'), findsOneWidget);

      // Conflict with English switch key (Control+Option+E).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.text('已用于「切换中英键」'), findsOneWidget);

      // Disable assistant shortcut via recorder button.
      await tester.tap(find.text('禁用'));
      await tester.pumpAndSettle();
      expect(mac.desktopAiAssistantHotkey, 'disabled');
      expect(mac.savedAiShortcuts, [('assistant', 'disabled')]);

      // Reset back to default via recorder button.
      await tester.tap(macRecord);
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复默认'));
      await tester.pumpAndSettle();
      expect(mac.desktopAiAssistantHotkey, 'Control+Alt+a');
      expect(mac.savedAiShortcuts.last, ('assistant', 'Control+Alt+a'));

      // Linux defaults: Ctrl+Alt+A, Ctrl+Alt+Y, Ctrl+Alt+P.
      final linux = _SwitchKeyController(BridgePlatform.linux);
      addTearDown(linux.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: linux.info.platform,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: linux,
              builder: (_, _) => InputSettingsPage(controller: linux),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('AI 润色与翻译'), findsOneWidget);
      expect(find.text('边输边译'), findsOneWidget);
      expect(find.text('边输边润色'), findsOneWidget);
      expect(find.text('Ctrl + Alt + A'), findsOneWidget);
      expect(find.text('Ctrl + Alt + Y'), findsOneWidget);
      expect(find.text('Ctrl + Alt + P'), findsOneWidget);

      // Windows defaults: Ctrl+Alt+A, Ctrl+Alt+T, Ctrl+Alt+P; refuse conflicts in recorder.
      final win = _SwitchKeyController(BridgePlatform.windows)
        ..desktopSwitcherHotkey = 'F8'
        ..desktopEnglishSwitchKey = 'Control+Alt+e';
      addTearDown(win.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: win.info.platform,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: win,
              builder: (_, _) => InputSettingsPage(controller: win),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Ctrl + Alt + T'), findsOneWidget);
      for (final label in const ['AI 润色与翻译', '边输边译', '边输边润色']) {
        final tile = tester.widget<SettingTile>(
          find.byWidgetPredicate(
            (widget) => widget is SettingTile && widget.label == label,
          ),
        );
        expect(tile.description, isNull, reason: '$label must have no explaining text');
      }

      final recordButton = find.byKey(
        const ValueKey('ai-assistant-hotkey-record-button'),
      );
      await tester.ensureVisible(recordButton);
      await tester.pump();
      await tester.tap(recordButton);
      await tester.pumpAndSettle();

      // Conflict with another AI action (Ctrl+Alt+T = 边输边译).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.text('已用于「边输边译」'), findsOneWidget);

      // Conflict with switcher hotkey (F8).
      await tester.sendKeyEvent(LogicalKeyboardKey.f8);
      await tester.pump();
      expect(find.text('已用于「方案选单快捷键」'), findsOneWidget);

      // Conflict with English switch key (Control+Alt+e).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(find.text('已用于「切换中英键」'), findsOneWidget);

      // Non-conflicting key (Ctrl+Alt+K) is accepted and saved.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(win.desktopAiAssistantHotkey, 'Control+Alt+k');
      expect(win.savedAiShortcuts, [('assistant', 'Control+Alt+k')]);
      expect(find.text('Ctrl + Alt + K'), findsOneWidget);
    },
  );

  test('buildShortcutConflicts gives switcher and schema English keys precedence over AI defaults', () {
    final conflicts = buildShortcutConflicts(
      englishSwitchKey: 'schema',
      schemaEnglishSwitchKeys: const ['Shift_L', 'F9', 'Control+Alt+p'],
      switcherHotkey: 'Control+Alt+a',
      schemaSwitcherHotkeys: const ['F4'],
      includeAiShortcuts: true,
      aiAssistantHotkey: 'Control+Alt+a',
      aiLiveTranslateHotkey: 'Control+Alt+t',
      aiLivePolishHotkey: 'Control+Alt+p',
      excludeOwner: '边输边译',
    );
    expect(conflicts['Control+Alt+a'], '方案选单快捷键');
    expect(conflicts['Control+Alt+p'], '切换中英键');
    expect(conflicts['F9'], '切换中英键');
    expect(conflicts.containsKey('Control+Alt+t'), isFalse);
  });

  testWidgets(
    'settings page, AI showcase, and setup guide update when switcher, English switch key, or active scheme shadows an AI shortcut',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final core = FakeCore()
        ..local = deployedLocal
        ..desktopSwitcherHotkey = 'disabled'
        ..desktopAiAssistantHotkey = 'F4';
      RustLib.initMock(api: core);
      addTearDown(() async {
        await core.events.close();
        RustLib.dispose();
      });

      final controller = AppController(
        info: const BridgeInfo(
          platform: BridgePlatform.macOs,
          appVersion: 'test',
          userRoot: '/isolated/keytao',
        ),
      );
      addTearDown(controller.dispose);
      await controller.refreshState();

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => SingleChildScrollView(
                padding: const EdgeInsets.all(AppSpace.s16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s16,
                  children: [
                    DesktopSettings(controller: controller),
                    AiSetupGuide(
                      controller: controller,
                      enablePrediction: () {},
                      accessibility: const AiAccessibilityStep(
                        effective: false,
                        badgeLabel: '未授权',
                        badgeTone: Tone.warning,
                        description: 'test',
                      ),
                    ),
                    AiFeatureShowcase(controller: controller),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final assistantCard = find.byKey(
        const ValueKey('ai-feature-card-desktop-assistant'),
      );
      await tester.ensureVisible(assistantCard);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(assistantCard);
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('F4'), findsWidgets);
      expect(find.textContaining('也可按 F4 打开完整浮窗'), findsOneWidget);

      // Switcher set to schema -> F4 shadowed -> settings, showcase, and setup guide show disabled/menu copy.
      core.onSetDesktopSwitcherHotkey = (key) {
        core.desktopAiAssistantHotkey = key == 'schema' ? 'disabled' : 'F4';
      };
      expect(await controller.saveDesktopSwitcherHotkey('schema'), isTrue);
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.desktopAiAssistantHotkey, 'disabled');
      expect(find.text('禁用'), findsOneWidget);
      expect(
        find.textContaining('在菜单栏输入法菜单选择「AI 润色与翻译」'),
        findsOneWidget,
      );
      expect(find.textContaining('也可按 F4 打开完整浮窗'), findsNothing);

      // English switch key shadows live_translate -> settings and showcase update.
      core.onSetDesktopEnglishSwitchKey = (key) {
        core.desktopAiLiveTranslateHotkey = key == 'Control+Alt+t'
            ? 'disabled'
            : 'Control+Alt+t';
      };
      expect(
        await controller.saveDesktopEnglishSwitchKey('Control+Alt+t'),
        isTrue,
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.desktopAiLiveTranslateHotkey, 'disabled');
      expect(find.text('禁用'), findsNWidgets(2));
      expect(find.textContaining('菜单栏输入法菜单开启「边输边译」'), findsOneWidget);

      // Active scheme change restores assistant and shadows live_polish.
      core.onSelectSchema = (schemaId) {
        core.desktopAiAssistantHotkey = 'Control+Alt+a';
        core.desktopAiLivePolishHotkey = schemaId == 'conflict'
            ? 'disabled'
            : 'Control+Alt+p';
      };
      expect(await controller.selectSchema('conflict'), isTrue);
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.desktopAiAssistantHotkey, 'Control+Alt+a');
      expect(controller.desktopAiLivePolishHotkey, 'disabled');
      expect(find.textContaining('也可按 ⌃⌥A 打开完整浮窗'), findsOneWidget);
      expect(
        find.textContaining('在菜单栏输入法菜单开启「边输边译」或「边输边润色」'),
        findsOneWidget,
      );
    },
  );
}
