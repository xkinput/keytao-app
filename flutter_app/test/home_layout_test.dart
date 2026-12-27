import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/theme.dart';

import 'view_fixture.dart';

void main() {
  testWidgets('workbench previews both desktop input modes', (tester) async {
    final controller = ViewController(BridgePlatform.macOs)..appUpdate = null;
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(child: InputPage(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    final hint = find.byKey(const ValueKey('mode-hint-preview'));
    final stage = find.byKey(const ValueKey('candidate-preview-stage'));
    expect(tester.getCenter(hint).dx, greaterThan(tester.getCenter(stage).dx));
    expect(tester.getCenter(hint).dy, greaterThan(tester.getCenter(stage).dy));
    expect(find.descendant(of: hint, matching: find.text('中')), findsWidgets);
    await tester.tap(hint);
    await tester.pumpAndSettle();
    expect(find.descendant(of: hint, matching: find.text('英')), findsWidgets);
    expect(find.descendant(of: hint, matching: find.text('中')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final platform in [
    BridgePlatform.macOs,
    BridgePlatform.windows,
    BridgePlatform.linux,
    BridgePlatform.android,
    BridgePlatform.ios,
  ]) {
    testWidgets(
      '${platform.name} workbench adapts trial and scheme shelf to its available width',
      (tester) async {
        final c = ViewController(platform)..appUpdate = null;
        addTearDown(c.dispose);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        for (final width in [390.0, 840.0, 960.0]) {
          tester.view.physicalSize = Size(width, 1200);
          await tester.pumpWidget(
            KeyTaoTheme(
              platform: platform,
              home: FScaffold(child: InputPage(controller: c)),
            ),
          );
          await tester.pumpAndSettle();
          final actions = finderRect(tester, 'input-deploy-button');
          final trial = finderRect(tester, 'workbench-trial-input');
          final schemeCard = finderRect(tester, 'workbench-current-card');
          final trialCard = finderRect(tester, 'workbench-trial-card');
          final stage = finderRect(tester, 'candidate-preview-stage');
          expect(trialCard.top, greaterThan(schemeCard.bottom));
          expect(schemeCard.width, trialCard.width);
          expect(schemeCard.bottom - actions.bottom, closeTo(17, 2.01));
          // The actions are at the end of the line below the name.
          if (width > 600) {
            expect(actions.right, closeTo(schemeCard.right - 17, 2.01));
            expect(schemeCard.height, lessThan(160));
          }
          // The keyboard of a tablet needs the whole width.
          if (width < 840 || c.isMobile) {
            expect(stage.top, greaterThan(trial.bottom));
            expect(stage.width, trialCard.width);
          } else {
            expect(stage.left, greaterThan(trial.right));
            expect(stage.top, trial.top);
            expect(stage.bottom, closeTo(trial.bottom, 2.01));
          }
          final shelf = find.byType(SchemeLibrarySections);
          expect(shelf, findsOneWidget);
          expect(tester.getTopLeft(shelf).dy, greaterThan(trial.bottom));
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('input-deploy-button')),
              matching: find.byIcon(AppIcons.playerPlay),
            ),
            findsOneWidget,
          );
          expect(find.text('输入试打'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
        final field = find.descendant(
          of: find.byKey(const ValueKey('workbench-trial-input')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(field, 'KeyTao');
        expect(tester.widget<EditableText>(field).controller.text, 'KeyTao');
      },
    );
  }
}

Rect finderRect(WidgetTester tester, String key) =>
    tester.getRect(find.byKey(ValueKey(key)));
