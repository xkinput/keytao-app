import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/settings/phone_pages.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import 'shots.dart';

const _captureKey = ValueKey('input-habits-settings-screenshot');

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await loadShotFonts();
    await Directory(shotsDirectory).create(recursive: true);
  });

  testWidgets(
    'settings phone 390 input habits',
    (tester) async {
      if (!shotsEnabled) return;
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      RustLib.initMock(api: ShotCore());
      addTearDown(RustLib.dispose);
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(390 * 2, 844 * 2);
      addTearDown(tester.view.reset);

      final c = ShotController(BridgePlatform.ios)
        ..activePage = AppPage.settings
        ..inputHabitsSettings = const InputHabitsSettingsDto(enabled: true)
        ..inputHabitsCount = 128;
      addTearDown(c.dispose);
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: KeyTaoTheme(
            platform: BridgePlatform.ios,
            scheme: UiColorSchemeDto.light,
            home: InputPage(controller: c),
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_captureKey),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        image.dispose();
        await File(
          '$shotsDirectory/settings-phone-390.png',
        ).writeAsBytes(png.buffer.asUint8List());
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'settings desktop 1200 input habits',
    (tester) async {
      if (!shotsEnabled) return;
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      RustLib.initMock(api: ShotCore());
      addTearDown(RustLib.dispose);
      const window = MethodChannel('ink.rea.keytao/window');
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(window, (_) async => null);
      addTearDown(() => messenger.setMockMethodCallHandler(window, null));
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(1200 * 2, 860 * 2);
      addTearDown(tester.view.reset);

      final c = ShotController(BridgePlatform.macOs)
        ..activePage = AppPage.settings
        ..inputHabitsSettings = const InputHabitsSettingsDto(enabled: true)
        ..inputHabitsCount = 128;
      addTearDown(c.dispose);
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: KeyTaoTheme(
            platform: BridgePlatform.macOs,
            scheme: UiColorSchemeDto.light,
            home: AppShell(controller: c),
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.takeException(), isNull);
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_captureKey),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        image.dispose();
        await File(
          '$shotsDirectory/settings-desktop-1200.png',
        ).writeAsBytes(png.buffer.asUint8List());
      });
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
