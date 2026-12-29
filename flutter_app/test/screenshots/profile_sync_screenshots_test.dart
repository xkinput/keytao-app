import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import 'shots.dart';

const _captureKey = ValueKey('profile-sync-screenshot');

class _SyncShotController extends ShotController {
  _SyncShotController(super.platform);

  Completer<bool>? pendingApply;

  @override
  Future<bool> applyCloudProfile() async {
    final completer = pendingApply;
    if (completer == null) return true;
    pendingApply = null;
    final ok = await completer.future;
    if (!ok) {
      schemeSyncError = '云端配置下载失败：网络连接超时';
    }
    return ok;
  }
}

void main() {
  setUpAll(() async {
    if (!shotsEnabled) return;
    await loadShotFonts();
    await Directory(shotsDirectory).create(recursive: true);
  });

  final cases = [
    (
      name: 'phone',
      platform: BridgePlatform.ios,
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      size: const Size(390, 844),
    ),
    (
      name: 'desktop',
      platform: BridgePlatform.macOs,
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      size: const Size(1280, 800),
    ),
  ];

  for (final c in cases) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'profile sync dialog ${c.name} ${brightness.name}',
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
          tester.view.physicalSize = c.size;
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

          await tester.pumpWidget(const SizedBox());
          rootBundle.clear();
          final applyCompleter = Completer<bool>();
          final controller = _SyncShotController(c.platform)
            ..pendingCloudProfile = {'active_scheme': 'txjx'}
            ..pendingApply = applyCompleter;
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            RepaintBoundary(
              key: _captureKey,
              child: KeyTaoTheme(
                platform: c.platform,
                scheme: brightness == Brightness.dark
                    ? UiColorSchemeDto.dark
                    : UiColorSchemeDto.light,
                home: AppShell(controller: controller),
              ),
            ),
          );
          await settle();
          expect(find.text('下载并应用'), findsOneWidget);

          // 1. Running state
          await tester.tap(find.text('下载并应用'));
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 60));
          }
          expect(find.text('正在应用…'), findsOneWidget);
          expect(tester.takeException(), isNull, reason: 'running');
          final runningBoundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(_captureKey),
          );
          await tester.runAsync(() async {
            final image = await runningBoundary.toImage();
            final png = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))!;
            image.dispose();
            await File(
              '$shotsDirectory/sync-running-${c.name}-${brightness.name}.png',
            ).writeAsBytes(png.buffer.asUint8List());
          });

          // 2. Failed state
          applyCompleter.complete(false);
          await settle();
          expect(find.text('重试'), findsOneWidget);
          await writePng('sync-failed-${c.name}-${brightness.name}');

          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 2));
        },
        variant: c.variant,
        skip: !shotsEnabled,
      );
    }
  }
}
