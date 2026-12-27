import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/rust/api/types.dart';

import 'view_fixture.dart';

void main() {
  testWidgets(
    'toast auto-dismisses even when accessibleNavigation is enabled',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );

      final controller = ViewController(BridgePlatform.android);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoApp(
          controller: controller,
          initialOnboarding: const OnboardingDto(completed: true),
        ),
      );
      await tester.pumpAndSettle();

      controller.showToast('已是最新版本');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('已是最新版本'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('已是最新版本'), findsNothing);
    },
  );

  testWidgets('a toast is out of the way of a tap', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.reset);
    final controller = ViewController(BridgePlatform.android);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoApp(
        controller: controller,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pumpAndSettle();

    controller.showToast('已是最新版本');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 550));
    final toast = tester.getRect(find.text('已是最新版本'));
    expect(
      toast.bottom,
      lessThan(tester.getRect(find.byKey(const ValueKey('nav-skin'))).top),
    );
    // The page below takes the tap, and the message leaves by itself.
    final hit = tester.hitTestOnBinding(toast.center);
    final message = tester.renderObject(find.text('已是最新版本'));
    expect(hit.path.map((entry) => entry.target), isNot(contains(message)));
    await tester.tapAt(toast.center);
    await tester.pump();
    expect(find.text('已是最新版本'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(find.text('已是最新版本'), findsNothing);
  });
}
