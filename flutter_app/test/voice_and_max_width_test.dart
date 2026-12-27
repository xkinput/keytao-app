import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart' show Pressable;
import 'package:keytao/src/ui/input_page.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/widgets.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart' show byLabel;
import 'view_fixture.dart';

class _SettingsFeatureController extends ViewController {
  _SettingsFeatureController(super.platform);

  final calls = <String>[];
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

  @override
  Future<bool> setVoiceInputEnabled(bool enabled) async {
    calls.add('enabled:$enabled');
    voiceInput = {...?voiceInput, 'enabled': enabled};
    notifyListeners();
    return true;
  }

  @override
  Future<bool> requestVoicePermission() async {
    calls.add('requestPermission');
    return true;
  }

  @override
  Future<bool> refreshVoiceInputStatus() async {
    calls.add('refreshVoiceInputStatus');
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

  testWidgets(
    'android picks a recognition service locally and opens only its available settings',
    (tester) async {
      final controller = _SettingsFeatureController(BridgePlatform.android)
        ..voiceInput = {
          'enabled': true,
          'ready': false,
          'recognitionAvailable': true,
          'engineInstalled': true,
          'engineSelected': true,
          'usesSystemDefault': false,
          'selectionInvalid': false,
          'selectedEngineName': 'Google Speech',
          'preferredEngineComponent': null,
          'engines': [
            {'label': 'Google Speech', 'component': 'google/google.Recognizer'},
            {'label': 'Offline Speech', 'component': 'offline/offline.Service'},
          ],
          'hasModelSettings': true,
          'permissionGranted': false,
          'permissionPermanentlyDenied': false,
        };
      const channel = MethodChannel('keytao/android');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setVoiceEngine') {
          final component = call.arguments['component'] as String?;
          controller.calls.add('setVoiceEngine:$component');
          return {
            ...controller.voiceInput!,
            'preferredEngineComponent': component,
            'selectedEngineName': component == null
                ? 'Google Speech'
                : 'Offline Speech',
            'hasModelSettings': component == null,
          };
        }
        controller.calls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await _pumpInputPage(tester, controller);

      expect(find.text(AppStrings.voiceInput), findsOneWidget);
      expect(find.text('Google Speech'), findsOneWidget);
      expect(find.text(AppStrings.voicePermissionMissing), findsOneWidget);

      final permissionButton = find.widgetWithText(
        ActionButton,
        AppStrings.voiceRequestPermission,
      );
      await tester.ensureVisible(permissionButton);
      await tester.pump();
      await tester.tap(permissionButton);
      await tester.pumpAndSettle();

      final engineButton = find.widgetWithText(
        ActionButton,
        AppStrings.voiceChooseEngine,
      );
      await tester.ensureVisible(engineButton);
      await tester.pump();
      await tester.tap(engineButton);
      await tester.pumpAndSettle();
      expect(find.text('Offline Speech'), findsOneWidget);
      expect(
        tester.widget<FTile>(find.widgetWithText(FTile, '跟随系统')).selected,
        isTrue,
      );
      await tester.tap(find.text('Offline Speech'));
      await tester.pumpAndSettle();
      expect(
        controller.voiceInput!['preferredEngineComponent'],
        'offline/offline.Service',
      );

      final modelButton = find.widgetWithText(
        ActionButton,
        AppStrings.voiceChooseModel,
      );
      expect(tester.widget<ActionButton>(modelButton).onPress, isNull);
      expect(find.text(AppStrings.voiceModelSettingsUnavailable), findsOneWidget);
      await tester.tap(engineButton);
      await tester.pumpAndSettle();
      expect(
        tester.widget<FTile>(find.widgetWithText(FTile, 'Offline Speech')).selected,
        isTrue,
      );
      await tester.tap(find.text('跟随系统'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(modelButton);
      await tester.pump();
      await tester.tap(modelButton);
      await tester.pumpAndSettle();

      expect(controller.calls, [
        'requestPermission',
        'setVoiceEngine:offline/offline.Service',
        'setVoiceEngine:null',
        'openVoiceModelSettings',
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'android voice controls remain usable while unrelated app work is pending',
    (tester) async {
      final controller = ViewController(BridgePlatform.android);
      final ready = {
        'enabled': true,
        'ready': true,
        'engineInstalled': true,
        'engineSelected': true,
        'selectedEngineName': 'Muse',
        'engines': [
          {'label': 'Muse', 'component': 'muse/muse.Recognizer'},
        ],
        'hasModelSettings': true,
        'permissionGranted': true,
      };
      controller.voiceInput = ready;
      final appWork = Completer<void>();
      final voiceCheck = Completer<Map<String, Object>>();
      final calls = <String>[];
      const channel = MethodChannel('keytao/android');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return switch (call.method) {
          'voiceInputStatus' => await voiceCheck.future,
          'setVoiceEngine' => {
            ...ready,
            'preferredEngineComponent': call.arguments['component'],
          },
          _ => null,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final work = controller.run(() => appWork.future);
      addTearDown(() {
        if (!appWork.isCompleted) appWork.complete();
        if (!voiceCheck.isCompleted) voiceCheck.complete(ready);
      });
      await _pumpInputPage(tester, controller);

      final voiceSection = find.byWidgetPredicate(
        (widget) => widget is Section && widget.title == AppStrings.voiceInput,
      );
      Finder button(String label) => find.descendant(
        of: voiceSection,
        matching: find.widgetWithText(ActionButton, label),
      );
      final recheck = button(AppStrings.recheck);
      final choose = button(AppStrings.voiceChooseEngine);
      final settings = button(AppStrings.voiceChooseModel);
      expect(find.text(AppStrings.ready), findsOneWidget);
      expect(controller.busy, isTrue);
      for (final control in [choose, settings, recheck]) {
        expect(tester.widget<ActionButton>(control).onPress, isNotNull);
      }
      await tester.ensureVisible(recheck);
      await tester.pump();
      await tester.tap(recheck);
      await tester.pump();
      expect(calls, ['voiceInputStatus']);
      expect(tester.widget<ActionButton>(recheck).onPress, isNull);
      voiceCheck.complete(ready);
      await tester.pumpAndSettle();

      await tester.ensureVisible(choose);
      await tester.pump();
      await tester.tap(choose);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FTile, 'Muse'));
      await tester.pumpAndSettle();
      expect(
        controller.voiceInput?['preferredEngineComponent'],
        'muse/muse.Recognizer',
      );
      await tester.ensureVisible(settings);
      await tester.pump();
      await tester.tap(settings);
      await tester.pumpAndSettle();
      expect(calls, [
        'voiceInputStatus',
        'setVoiceEngine',
        'openVoiceModelSettings',
      ]);
      expect(controller.busy, isTrue);
      appWork.complete();
      await work;
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'ios shows voice input guidance without android permission controls',
    (tester) async {
      final controller = _SettingsFeatureController(BridgePlatform.ios);
      await _pumpInputPage(tester, controller);

      expect(find.text(AppStrings.voiceInput), findsOneWidget);
      expect(find.text(AppStrings.voiceIosHint), findsOneWidget);
      expect(find.text(AppStrings.voiceRequestPermission), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}
