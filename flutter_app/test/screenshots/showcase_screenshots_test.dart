import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/showcase.dart';

import 'shots.dart';

void main() => shots((s) async {
  Future<void> openShowcase({BridgePlatform? platform}) async {
    final c = ShotController(platform ?? s.platform);
    await s.open(
      c,
      home: AmbientGround(
        child: PageScaffold(
          title: 'AI 智能服务',
          children: [AiFeatureShowcase(controller: c)],
        ),
      ),
    );
  }

  await openShowcase();
  if (s.phone) {
    await s.shoot('showcase-playing');
    // Feature 0: 边输边译 / 边输边润色 (step 2: live translation strip + keyboard).
    await s.tap(find.byKey(const ValueKey('demo-step-mobile-live-translate-2')));
    await s.shoot('showcase-live');

    // Feature 1: AI 润色与翻译 (step 2: in-keyboard polish sheet).
    await s.tap(find.byKey(const ValueKey('ai-feature-card-mobile-transform')));
    await s.tap(find.byKey(const ValueKey('demo-step-mobile-transform-2')));
    await s.shoot('showcase-sheet');

    // Feature 3: AI 错字修复 (step 2: strikethrough correction strip + keyboard).
    await s.tap(
      find.byKey(const ValueKey('ai-feature-card-mobile-correction')),
    );
    await s.tap(find.byKey(const ValueKey('demo-step-mobile-correction-2')));
    await s.shoot('showcase-correction');

    // Feature 3 step 3: final fixed state.
    await s.tap(find.byKey(const ValueKey('demo-step-mobile-correction-3')));
    await s.shoot('showcase-done');
  } else {
    // Feature 0: 云端联想与续写 (step 2: floating cloud candidates).
    await s.tap(find.byKey(const ValueKey('demo-step-desktop-predict-2')));
    await s.shoot('showcase-predict');

    // Feature 1: AI 错字修复 (step 2: floating correction chip above editor).
    await s.tap(
      find.byKey(const ValueKey('ai-feature-card-desktop-correction')),
    );
    await s.tap(find.byKey(const ValueKey('demo-step-desktop-correction-2')));
    await s.shoot('showcase-correction');

    // Feature 3: AI 润色与翻译 (step 2: floating assist panel).
    await s.tap(
      find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
    );
    await s.tap(find.byKey(const ValueKey('demo-step-desktop-assistant-2')));
    await s.shoot('showcase-assist');

    // Feature 0 step 3: final committed state.
    await s.tap(find.byKey(const ValueKey('ai-feature-card-desktop-predict')));
    await s.tap(find.byKey(const ValueKey('demo-step-desktop-predict-3')));
    await s.shoot('showcase-done');

    if (s.size.width >= 1200) {
      await openShowcase(platform: BridgePlatform.windows);
      await s.tap(
        find.byKey(const ValueKey('ai-feature-card-desktop-assistant')),
      );
      await s.tap(find.byKey(const ValueKey('demo-step-desktop-assistant-0')));
      await s.shoot('showcase-windows-tray');
    }
  }
});
