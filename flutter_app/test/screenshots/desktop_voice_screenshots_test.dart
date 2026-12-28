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
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import 'shots.dart';

const _manifestBytes = 254208320;
const _captureKey = ValueKey('desktop-voice-screenshot');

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

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await loadShotFonts();
    await Directory(shotsDirectory).create(recursive: true);
  });

  for (final (osName, platform) in const [
    ('mac', BridgePlatform.macOs),
    ('windows', BridgePlatform.windows),
  ]) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'desktop voice 1280 $osName ${brightness.name}',
        (tester) async {
          debugDisableShadows = false;
          addTearDown(() => debugDisableShadows = true);
          RustLib.initMock(api: ShotCore());
          addTearDown(RustLib.dispose);
          const window = MethodChannel('ink.rea.keytao/window');
          final messenger = tester.binding.defaultBinaryMessenger
            ..setMockMethodCallHandler(window, (_) async => null);
          addTearDown(() => messenger.setMockMethodCallHandler(window, null));
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final dispatcher = tester.platformDispatcher
            ..platformBrightnessTestValue = brightness;
          addTearDown(dispatcher.clearPlatformBrightnessTestValue);

          Future<void> settle() async {
            for (var i = 0; i < 10; i++) {
              await tester.pump(const Duration(milliseconds: 60));
            }
          }

          Future<void> writePng(String name) async {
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

          Future<ShotController> open({
            required SpeechModelStatusDto model,
            required String engine,
            double height = 1080,
          }) async {
            tester.view.physicalSize = Size(1280, height);
            await tester.pumpWidget(const SizedBox());
            rootBundle.clear();
            final c = ShotController(platform)
              ..activePage = AppPage.settings
              ..desktopVoiceEngine = engine
              ..speechModel = model;
            addTearDown(c.dispose);
            await tester.pumpWidget(
              RepaintBoundary(
                key: _captureKey,
                child: KeyTaoTheme(
                  platform: platform,
                  scheme: brightness == Brightness.dark
                      ? UiColorSchemeDto.dark
                      : UiColorSchemeDto.light,
                  home: AppShell(controller: c),
                ),
              ),
            );
            await settle();
            return c;
          }

          // 1. Model missing (none)
          await open(
            model: _modelDto('none'),
            engine: platform == BridgePlatform.macOs ? 'system' : 'sensevoice',
          );
          await writePng('$osName-missing-${brightness.name}');

          // 2. Model downloading (42% = 107 / 254 MB)
          await open(
            model: _modelDto(
              'downloading',
              done: 106767494,
              total: _manifestBytes,
            ),
            engine: platform == BridgePlatform.macOs ? 'system' : 'sensevoice',
          );
          await writePng('$osName-downloading-${brightness.name}');

          // 3. Model in use (ready + SenseVoice)
          await open(
            model: _modelDto('ready', installed: true),
            engine: 'sensevoice',
          );
          await writePng('$osName-in-use-${brightness.name}');

          // 4. Voice shortcut recorder dialog
          final recordButton = find.byKey(
            const ValueKey('voice-hotkey-record-button'),
          );
          await tester.ensureVisible(recordButton);
          await settle();
          await tester.tap(recordButton);
          await settle();
          await writePng('$osName-shortcut-dialog-${brightness.name}');

          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 5));
        },
        skip: !shotsEnabled,
      );
    }
  }
}
