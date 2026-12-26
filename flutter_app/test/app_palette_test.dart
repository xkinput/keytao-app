import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _SkinController extends ViewController {
  _SkinController() : super(BridgePlatform.macOs);
  bool custom = false;
  bool failRead = false;
  int reads = 0;

  void applyCustomSkin() {
    custom = true;
    skinRevision++;
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> getThemeEditor() async {
    reads++;
    if (failRead) throw StateError('Skin read failed');
    final snapshot = await super.getThemeEditor();
    if (custom) {
      final dark = snapshot['resolvedDark'];
      dark['panel']['background'] = {
        'alpha': 255,
        'red': 9,
        'green': 40,
        'blue': 28,
      };
      dark['candidate']['foreground'] = dark['panel']['background'];
      snapshot['resolvedLight'] = dark;
    }
    return snapshot;
  }
}

double contrastRatio(Color foreground, Color background) {
  final first = foreground.computeLuminance();
  final second = background.computeLuminance();
  return (math.max(first, second) + .05) / (math.min(first, second) + .05);
}

void main() {
  testWidgets('skin read failure between frames falls back and can recover', (
    tester,
  ) async {
    final controller = _SkinController();
    addTearDown(controller.dispose);
    final key = GlobalKey();
    await tester.pumpWidget(
      ActiveSkinTheme(
        controller: controller,
        home: SizedBox(key: key),
      ),
    );
    await tester.pumpAndSettle();
    controller.failRead = true;
    controller.applyCustomSkin();
    await tester.idle();
    await tester.pumpAndSettle();
    final context = key.currentContext!;
    expect(tester.takeException(), isNull);
    expect(
      AppPalette.of(context).ground,
      AppPalette.forAccent(
        Theme.of(context).brightness,
        ChromeAccent.defaultColor,
      ).ground,
    );
    controller.failRead = false;
    controller.applyCustomSkin();
    await tester.pumpAndSettle();
    expect(Theme.of(context).brightness, Brightness.dark);
    expect(controller.reads, 3);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'app uses both skin variants and updates when a custom skin keeps the same accent',
    (tester) async {
      final controller = _SkinController();
      addTearDown(controller.dispose);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final key = GlobalKey();
      final dispatcher = tester.platformDispatcher;
      dispatcher.platformBrightnessTestValue = Brightness.light;
      await tester.pumpWidget(
        ActiveSkinTheme(
          controller: controller,
          home: SizedBox(key: key),
        ),
      );
      await tester.pumpAndSettle();

      final context = key.currentContext!;
      final light = AppPalette.of(context).ground;
      final accent = ChromeAccent.of(context);
      dispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      final dark = AppPalette.of(context).ground;
      expect(Theme.of(context).brightness, Brightness.dark);
      expect(dark, isNot(light));
      expect(controller.reads, 1);

      dispatcher.platformBrightnessTestValue = Brightness.light;
      controller.applyCustomSkin();
      await tester.pumpAndSettle();
      final custom = AppPalette.of(context);
      expect(custom.ground, isNot(dark));
      expect(ChromeAccent.of(context), accent);
      expect(Theme.of(context).brightness, Brightness.dark);
      expect(Theme.of(context).scaffoldBackgroundColor, custom.ground);
      expect(context.theme.colors.background, custom.ground);
      expect(context.theme.colors.card, custom.surface);
      expect(context.theme.colors.primary, accent);
      expect(context.theme.colors.foreground, custom.ink);
      for (final bg in [custom.ground, custom.surface, custom.controlSurface]) {
        expect(contrastRatio(custom.ink, bg), greaterThanOrEqualTo(4.5));
        expect(contrastRatio(custom.muted, bg), greaterThanOrEqualTo(4.5));
      }
      expect(controller.reads, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('translucent skin accent is composited over an opaque ground', () async {
    final controller = _SkinController();
    addTearDown(controller.dispose);
    final snapshot = await controller.getThemeEditor();
    const rawAccent = Color(0x803264D0);
    for (final (brightness, variant) in [
      (Brightness.light, 'resolvedLight'),
      (Brightness.dark, 'resolvedDark'),
    ]) {
      final skin = snapshot[variant] as Map<String, dynamic>;
      skin['ui']['accentColor'] = {
        'alpha': 128,
        'red': 50,
        'green': 100,
        'blue': 208,
      };
      if (brightness == Brightness.light) {
        skin['ui']['backgroundColor'] = {
          'alpha': 255,
          'red': 255,
          'green': 255,
          'blue': 255,
        };
      }
      final result = AppPalette.fromSkin(skin, brightness, mobile: false);
      expect(result.accent.a, 1);
      expect(result.accent, Color.alphaBlend(rawAccent, result.palette.ground));
    }
  });

  test('accent tint keeps app text at WCAG AA contrast', () {
    for (final brightness in Brightness.values) {
      final base = brightness == Brightness.dark
          ? AppPalette.dark
          : AppPalette.light;
      for (final accent in const [
        Color(0xFF000000),
        Color(0xFFFFFFFF),
        ChromeAccent.defaultColor,
        Color(0xFFFFC301),
        Color(0xFF0F9F8F),
      ]) {
        final palette = AppPalette.forAccent(brightness, accent);
        expect(
          contrastRatio(ChromeAccent.foreground(accent), accent),
          greaterThanOrEqualTo(4.5),
        );
        expect(palette.ink, base.ink);
        expect(palette.muted, base.muted);
        expect(palette.mutedSecondary, base.mutedSecondary);
        expect(palette.success, base.success);
        expect(palette.successForeground, base.successForeground);
        expect(palette.error, base.error);
        for (final (background, neutral) in [
          (palette.ground, base.ground),
          (palette.surface, base.surface),
          (palette.controlSurface, base.controlSurface),
          (palette.hairline, base.hairline),
        ]) {
          expect(background, isNot(neutral));
          for (final foreground in [palette.ink, palette.muted]) {
            expect(
              contrastRatio(foreground, background),
              greaterThanOrEqualTo(4.5),
              reason: '$brightness with $accent, $foreground on $background',
            );
          }
        }
      }
    }
  });
}
