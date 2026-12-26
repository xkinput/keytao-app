import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

double contrastRatio(Color foreground, Color background) {
  final first = foreground.computeLuminance();
  final second = background.computeLuminance();
  return (math.max(first, second) + .05) / (math.min(first, second) + .05);
}

void main() {
  testWidgets('外观 alone picks light or dark, on every platform', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    final key = GlobalKey();
    for (final platform in BridgePlatform.values) {
      for (final system in Brightness.values) {
        tester.platformDispatcher.platformBrightnessTestValue = system;
        for (final (scheme, expected) in [
          (UiColorSchemeDto.auto, system),
          (UiColorSchemeDto.light, Brightness.light),
          (UiColorSchemeDto.dark, Brightness.dark),
        ]) {
          await tester.pumpWidget(
            KeyTaoTheme(
              platform: platform,
              scheme: scheme,
              home: SizedBox(key: key),
            ),
          );
          await tester.pumpAndSettle();
          final context = key.currentContext!;
          final palette = AppPalette.of(context);
          expect(palette, same(AppPalette.resolve(expected)));
          expect(Theme.of(context).brightness, expected);
          expect(Theme.of(context).scaffoldBackgroundColor, palette.ground);
          expect(context.theme.colors.background, palette.ground);
          expect(context.theme.colors.card, palette.surface);
          expect(context.theme.colors.foreground, palette.ink);
          expect(context.theme.colors.primary, const Color(0xFF3B73D9));
        }
      }
    }
  });

  testWidgets('high contrast and the App switch both turn glass off', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final key = GlobalKey();
    Future<bool> glass({bool on = true}) async {
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          glass: on,
          home: SizedBox(key: key),
        ),
      );
      return AppPalette.of(key.currentContext!).glass;
    }

    expect(await glass(), isTrue);
    expect(await glass(on: false), isFalse);
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(highContrast: true);
    expect(await glass(), isFalse);
  });

  testWidgets('减少动画 reaches Forui and keeps the focus highlight live', (
    tester,
  ) async {
    final key = GlobalKey();
    final app = KeyTaoTheme(
      platform: BridgePlatform.macOs,
      home: SizedBox(key: key),
    );
    Future<FAccessibilityContext> pump({required bool reduce}) async {
      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData.fromView(
            tester.view,
          ).copyWith(disableAnimations: reduce),
          child: app,
        ),
      );
      return key.currentContext!.accessibility;
    }

    expect((await pump(reduce: false)).motion, FAccessibilityMotion.all);
    expect((await pump(reduce: true)).motion, FAccessibilityMotion.disabled);
    addTearDown(
      () => FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.automatic,
    );
    for (final (strategy, highlight) in [
      (FocusHighlightStrategy.alwaysTouch, false),
      (FocusHighlightStrategy.alwaysTraditional, true),
    ]) {
      FocusManager.instance.highlightStrategy = strategy;
      await tester.pump();
      expect(key.currentContext!.accessibility.focusHighlight, highlight);
    }
  });

  test('width classes change at 600, 840 and 1200', () {
    expect(
      [0.0, 599.9, 600.0, 839.9, 840.0, 1199.9, 1200.0].map(WidthClass.from),
      [
        WidthClass.compact,
        WidthClass.compact,
        WidthClass.medium,
        WidthClass.medium,
        WidthClass.expanded,
        WidthClass.expanded,
        WidthClass.large,
      ],
    );
  });
}
