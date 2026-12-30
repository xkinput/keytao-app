import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/settings/desktop_settings.dart';
import 'package:keytao/src/ui/features/settings/windows_hotkey_probe.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'controller_parity_test.dart' show FakeAndroid, FakeCore, deployedLocal;
import 'screenshots/shots.dart' show loadShotFonts;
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
  test('parses Windows AI and voice shortcuts into RegisterHotKey modifiers and VK', () {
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
    expect(parseWindowsHotkey('disabled'), isNull);
    expect(parseWindowsHotkey(''), isNull);
    expect(parseWindowsHotkey('schema'), isNull);
    // Bare key without modifiers is not a valid hotkey combination.
    expect(parseWindowsHotkey('r'), isNull);
  });

  test('recognizes only Win32 error 1409 as hotkey taken by another program', () {
    expect(isHotkeyTakenWin32Error(1409), isTrue);
    expect(isHotkeyTakenWin32Error(0), isFalse);
    expect(isHotkeyTakenWin32Error(5), isFalse);
    expect(isHotkeyTakenWin32Error(87), isFalse);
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

    // Optional screenshot export when KEYTAO_WINDOWS_VOICE_SHOTS is set.
    final shotsDir = Platform.environment['KEYTAO_WINDOWS_VOICE_SHOTS'];
    if (shotsDir != null && shotsDir.isNotEmpty) {
      await tester.runAsync(() async {
        await loadShotFonts();
        Directory(shotsDir).createSync(recursive: true);
      });
      tester.view.physicalSize = const Size(760 * 2, 920 * 2);
      tester.view.devicePixelRatio = 2.0;
      for (final (name, scheme) in [
        ('settings-row-light.png', UiColorSchemeDto.light),
        ('settings-row-dark.png', UiColorSchemeDto.dark),
      ]) {
        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundaryKey,
            child: KeyTaoTheme(
              platform: BridgePlatform.windows,
              scheme: scheme,
              home: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: DesktopSettings(
                    controller: c,
                    probeWindowsHotkey: (spec) async =>
                        spec == 'Control+Alt+a' || spec == 'Control+Shift+v',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final boundary =
            boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final bytes = await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2.0);
          try {
            return await image.toByteData(format: ui.ImageByteFormat.png);
          } finally {
            image.dispose();
          }
        });
        File('$shotsDir/$name').writeAsBytesSync(bytes!.buffer.asUint8List());
      }
    }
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
