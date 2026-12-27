import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/ai/showcase_specs.dart';

import 'shots.dart';

void _setAccessibilityDenied(WidgetTester tester) {
  const channel = MethodChannel('ink.rea.keytao/window');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
    call,
  ) async {
    if (call.method == 'resolveSystemFontFamily') {
      return (call.arguments as Map)['family'];
    }
    if (call.method == 'checkImeAccessibilityStatus') {
      return const {
        'installed': true,
        'trusted': false,
        'effective': false,
        'needsRestart': false,
      };
    }
    return null;
  });
}

void main() => shots((s) async {
  Future<void> openShowcase({BridgePlatform? platform}) async {
    _setAccessibilityDenied(s.tester);
    final c = ShotController(platform ?? s.platform)
      ..cloudPredictionSettings = const CloudPredictionSettingsDto(
        enabled: false,
        composing: true,
        trigger: CloudPredictionTriggerDto.auto,
        delayMs: 650,
        digitSelect: false,
        contextChars: 48,
      );
    await s.open(c, page: AppPage.ai);
  }

  if (s.size.width != 700) {
    await openShowcase();
    final features = showcaseFeaturesFor(s.platform);
    for (var f = 0; f < features.length; f++) {
      final feature = features[f];
      await s.tap(find.byKey(ValueKey('ai-feature-card-${feature.id}')));
      for (var step = 0; step < feature.stepLabels.length; step++) {
        await s.tap(find.byKey(ValueKey('demo-step-${feature.id}-$step')));
        await s.shootFull('showcase-f${f + 1}-s${step + 1}');
      }
    }
  }

  if (s.size.width == 700) {
    await openShowcase(platform: BridgePlatform.ios);
    await s.tap(
      find.byKey(const ValueKey('demo-step-mobile-live-translate-2')),
    );
    await s.shootFull('showcase-phone-f1-s3');
  }

  if (!s.phone && s.size.width >= 1200) {
    await openShowcase(platform: BridgePlatform.windows);
    await s.tap(
      find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
    );
    for (var step = 0; step < 4; step++) {
      await s.tap(
        find.byKey(ValueKey('demo-step-desktop-assistant-$step')),
      );
      await s.shootFull('showcase-win-f4-s${step + 1}');
    }
  }
});
