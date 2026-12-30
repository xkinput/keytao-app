import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/settings/desktop_settings.dart';
import 'package:keytao/src/ui/features/settings/windows_hotkey_probe.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeAndroid, FakeCore, deployedLocal;
import 'view_fixture.dart' show linuxStatus, windowsStatus;

(AppController, FakeCore) _makeController(BridgePlatform platform) {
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
      desktopVoiceSupported: true,
    ),
    android: FakeAndroid(api.calls),
  )
    ..local = deployedLocal
    ..windowsIme = windowsStatus()
    ..linuxIme = linuxStatus
    ..macosIme = const MacosImeStatusDto(
      installed: true,
      appPath: '/Library/Input Methods/KeyTao.app',
      message: '',
    )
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
  if (platform != BridgePlatform.macOs) {
    c.desktopVoiceEngine = 'sensevoice';
  }
  return (c, api);
}

void main() {
  test('parses Windows AI and voice shortcuts including bare F1-F24 only', () {
    expect(
      parseWindowsHotkey('Control+Alt+r'),
      (modifiers: winModControl | winModAlt, vk: 0x52),
    );
    expect(
      parseWindowsHotkey('Control+Alt+a'),
      (modifiers: winModControl | winModAlt, vk: 0x41),
    );
    expect(
      parseWindowsHotkey('Control+Shift+F9'),
      (modifiers: winModControl | winModShift, vk: 0x78),
    );
    expect(
      parseWindowsHotkey('Alt+grave'),
      (modifiers: winModAlt, vk: 0xC0),
    );
    // Bare F1-F24 are valid shortcuts and must be probed with modifiers == 0.
    expect(parseWindowsHotkey('F1'), (modifiers: 0, vk: 0x70));
    expect(parseWindowsHotkey('F8'), (modifiers: 0, vk: 0x77));
    expect(parseWindowsHotkey('f12'), (modifiers: 0, vk: 0x7B));
    expect(parseWindowsHotkey('F24'), (modifiers: 0, vk: 0x87));

    expect(parseWindowsHotkey('disabled'), isNull);
    expect(parseWindowsHotkey(''), isNull);
    expect(parseWindowsHotkey('schema'), isNull);
    // Bare letters, digits, punctuation, and out-of-range F-keys must not be probed.
    expect(parseWindowsHotkey('r'), isNull);
    expect(parseWindowsHotkey('1'), isNull);
    expect(parseWindowsHotkey('space'), isNull);
    expect(parseWindowsHotkey('F0'), isNull);
    expect(parseWindowsHotkey('F25'), isNull);
  });

  testWidgets('Windows settings probe AI and voice shortcuts on open and after change', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final (c, _) = _makeController(BridgePlatform.windows);
    final probed = <String>[];
    final takenSpecs = <String>{'Control+Alt+a', 'Control+Alt+r'};

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.windows,
        scheme: UiColorSchemeDto.light,
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: DesktopSettings(
              controller: c,
              probeWindowsHotkey: (spec) async {
                probed.add(spec);
                return takenSpecs.contains(spec);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      probed,
      containsAll(['Control+Alt+a', 'Control+Alt+t', 'Control+Alt+p', 'Control+Alt+r']),
    );
    expect(find.text(windowsHotkeyTakenNote), findsNWidgets(2));

    // Verify warning tone color matches AppPalette.warningText.
    final noteText = tester.widget<Text>(find.text(windowsHotkeyTakenNote).first);
    final palette = AppPalette.of(tester.element(find.text(windowsHotkeyTakenNote).first));
    expect(noteText.style?.color, palette.warningText);

    // Changing the voice hotkey to a free shortcut re-probes and clears the warning.
    probed.clear();
    expect(await c.saveDesktopVoiceHotkey('Control+Shift+v'), isTrue);
    await tester.pumpAndSettle();
    expect(probed, contains('Control+Shift+v'));
    expect(find.text(windowsHotkeyTakenNote), findsOneWidget);
  });

  testWidgets('Windows settings skip hotkey probing while recorder dialog is open and re-probe on close', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final (c, _) = _makeController(BridgePlatform.windows);
    final probed = <String>[];

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.windows,
        scheme: UiColorSchemeDto.light,
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: DesktopSettings(
              controller: c,
              probeWindowsHotkey: (spec) async {
                probed.add(spec);
                return false;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    probed.clear();

    // Open the voice hotkey recorder dialog.
    await tester.tap(find.byKey(const ValueKey('voice-hotkey-record-button')));
    await tester.pumpAndSettle();

    // Changing a shortcut while the recorder dialog is open must NOT trigger probing.
    expect(await c.saveDesktopAiShortcut('assistant', 'F8'), isTrue);
    await tester.pumpAndSettle();
    expect(probed, isEmpty, reason: 'must not probe while recorder dialog is open');

    // Closing the recorder dialog triggers a fresh probe.
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(
      probed,
      containsAll(['F8', 'Control+Alt+t', 'Control+Alt+p', 'Control+Alt+r']),
      reason: 'must re-probe once recorder dialog closes',
    );
    expect(probed.length, 4, reason: 'closing recorder must probe each shortcut once');

    // Saving a new shortcut from the recorder probes once with the saved value
    // (no duplicate back-to-back probe from _recordShortcut finally + _saveVoiceHotkey).
    probed.clear();
    await tester.tap(find.byKey(const ValueKey('voice-hotkey-record-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('禁用'));
    await tester.pumpAndSettle();
    expect(
      probed,
      ['F8', 'Control+Alt+t', 'Control+Alt+p', 'disabled'],
      reason: 'saving from recorder must run a single probe pass with the saved value',
    );
  });

  for (final platform in [BridgePlatform.macOs, BridgePlatform.linux]) {
    testWidgets('${platform.name} settings never probe or show Windows hotkey warning', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 1200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final (c, _) = _makeController(platform);
      var probeCalls = 0;
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: platform,
          scheme: UiColorSchemeDto.light,
          home: Scaffold(
            body: SingleChildScrollView(
              child: DesktopSettings(
                controller: c,
                probeWindowsHotkey: (_) async {
                  probeCalls++;
                  return true;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(probeCalls, 0, reason: '${platform.name} must not probe Windows hotkeys');
      expect(find.text(windowsHotkeyTakenNote), findsNothing);
    });
  }
}
