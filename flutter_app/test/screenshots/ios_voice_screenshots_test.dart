import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/core.dart' show SpeechModelStatusDto;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart'
    show SettingsSubPage;
import 'package:keytao/src/ui/features/settings/tools_page.dart';
import 'package:keytao/src/ui/features/settings/voice_section.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart' show openSubPage;
import 'package:keytao/src/ui/theme.dart';

import 'shots.dart';

const _manifestBytes = 254208320;
const _captureKey = ValueKey('ios-voice-screenshot');

SpeechModelStatusDto _modelDto(
  String kind, {
  int done = 0,
  int total = 0,
  bool installed = false,
}) => SpeechModelStatusDto(
  id: 'sensevoice-small',
  kind: kind,
  installed: installed,
  done: BigInt.from(done),
  total: BigInt.from(total),
  version: installed ? '2026-06-21-4ae45c94' : null,
  size: installed ? BigInt.from(_manifestBytes) : null,
  installedVersion: installed ? '2026-06-21-4ae45c94' : null,
  installedSize: installed ? BigInt.from(_manifestBytes) : null,
  availableVersion: '2026-06-21-4ae45c94',
  availableSize: BigInt.from(_manifestBytes),
);

Map<String, dynamic> _voiceStatus({
  bool enabled = true,
  String permission = 'granted',
}) => {
  'enabled': enabled,
  'permission': permission,
  'warmUntil': null,
  'recording': false,
};

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await loadShotFonts();
    await Directory(shotsDirectory).create(recursive: true);
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'ios voice page 390 ${brightness.name}',
      (tester) async {
        debugDisableShadows = false;
        addTearDown(() => debugDisableShadows = true);
        RustLib.initMock(api: ShotCore());
        addTearDown(RustLib.dispose);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 700);
        addTearDown(tester.view.reset);
        final dispatcher = tester.platformDispatcher
          ..platformBrightnessTestValue = brightness;
        addTearDown(dispatcher.clearPlatformBrightnessTestValue);

        Future<void> settle() async {
          for (var i = 0; i < 10; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }
        }

        Future<void> capture({
          required String name,
          required Map<String, dynamic> voice,
          required SpeechModelStatusDto model,
          bool fullAccess = true,
        }) async {
          await tester.pumpWidget(const SizedBox());
          rootBundle.clear();
          final shellController = ShotController(BridgePlatform.ios)
            ..activePage = AppPage.settings;
          final c = ShotController(BridgePlatform.ios)
            ..iosKeyboardEnabled = true
            ..iosKeyboardFullAccess = fullAccess
            ..voiceInput = voice
            ..speechModel = model;
          addTearDown(shellController.dispose);
          addTearDown(c.dispose);
          await tester.pumpWidget(
            RepaintBoundary(
              key: _captureKey,
              child: KeyTaoTheme(
                platform: BridgePlatform.ios,
                scheme: brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: AppShell(controller: shellController),
              ),
            ),
          );
          await settle();
          openSubPage(
            tester.element(find.byType(AppShell)),
            c,
            (_) => ListenableBuilder(
              listenable: c,
              builder: (_, _) => SettingsSubPage(
                title: ToolsPage.title,
                children: [VoiceSection(controller: c)],
              ),
            ),
          );
          await settle();
          expect(tester.takeException(), isNull, reason: name);
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_captureKey),
          );
          await tester.runAsync(() async {
            final image = await boundary.toImage();
            final png = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))!;
            image.dispose();
            await File(
              '$shotsDirectory/$name.png',
            ).writeAsBytes(png.buffer.asUint8List());
          });
        }

        await capture(
          name: 'page-none-${brightness.name}',
          voice: _voiceStatus(permission: 'granted'),
          model: _modelDto('none'),
        );
        await capture(
          name: 'page-downloading-${brightness.name}',
          voice: _voiceStatus(permission: 'granted'),
          model: _modelDto(
            'downloading',
            done: 106767494,
            total: _manifestBytes,
          ),
        );
        await capture(
          name: 'page-ready-${brightness.name}',
          voice: _voiceStatus(permission: 'granted'),
          model: _modelDto('ready', installed: true),
        );
        await capture(
          name: 'page-needs-permission-${brightness.name}',
          voice: _voiceStatus(permission: 'undetermined'),
          model: _modelDto('ready', installed: true),
        );

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      skip: !shotsEnabled,
    );
  }
}
