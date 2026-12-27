import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart' show Pressable;
import 'package:keytao/src/ui/features/settings/settings_page.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart' show byLabel;
import 'view_fixture.dart';

class _SettingsFeatureController extends ViewController {
  _SettingsFeatureController(super.platform);

  final savedMaxWidths = <double?>[];

  @override
  Future<bool> saveCandidatePanelMaxWidth(double? value) async {
    savedMaxWidths.add(value);
    final current = uiSettings!;
    uiSettings = ImeUiSettingsDto(
      colorScheme: current.colorScheme,
      effectiveColorScheme: current.effectiveColorScheme,
      orientation: current.orientation,
      embeddedComposition: current.embeddedComposition,
      hideCandidatePanel: current.hideCandidatePanel,
      showTrayModeIndicator: current.showTrayModeIndicator,
      candidatePanelMaxWidth: value,
      effectiveEmbeddedComposition: current.effectiveEmbeddedComposition,
      accentColor: current.accentColor,
      cornerRadius: current.cornerRadius,
      backgroundColor: current.backgroundColor,
      fontSize: current.fontSize,
      themeExists: current.themeExists,
      themePath: current.themePath,
      message: current.message,
    );
    notifyListeners();
    return true;
  }
}

Future<void> _pumpInputPage(
  WidgetTester tester,
  ViewController controller,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(720, 1200);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: FScaffold(
        child: ListenableBuilder(
          listenable: controller,
          builder: (_, _) => controller.isMobile ? InputSettingsPage(controller: controller) : SkinPage(controller: controller),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'desktop shows candidate panel max width setting and resets to 640px',
    (tester) async {
      final controller = _SettingsFeatureController(BridgePlatform.macOs);
      await _pumpInputPage(tester, controller);
      await tester.tap(find.text('候选框').hitTestable());
      await tester.pumpAndSettle();

      final sliderFinder = find.byKey(
        const ValueKey('pc-candidate-panel-max-width'),
      );
      expect(sliderFinder, findsOneWidget);
      expect(find.text(AppStrings.candidatePanelMaxWidth), findsOneWidget);
      expect(find.descendant(of: sliderFinder, matching: find.text('640 px')), findsOneWidget);
      final reset = byLabel('候选条最大宽度：恢复默认');
      bool canReset() => tester.widget<Pressable>(reset).onPress != null;
      expect(canReset(), isFalse);

      await controller.saveCandidatePanelMaxWidth(560);
      await tester.pumpAndSettle();
      expect(find.text('560 px'), findsOneWidget);

      expect(canReset(), isTrue);
      await tester.tap(reset);
      await tester.pumpAndSettle();

      expect(controller.savedMaxWidths, [560.0, null]);
      expect(controller.uiSettings!.candidatePanelMaxWidth, isNull);
      expect(find.descendant(of: sliderFinder, matching: find.text('640 px')), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
