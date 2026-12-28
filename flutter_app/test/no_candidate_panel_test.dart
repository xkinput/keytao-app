import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart' show FScaffold;
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/color_picker.dart';
import 'package:keytao/src/ui/features/settings/settings_page.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart' show sliderOf;
import 'view_fixture.dart';

class _PanelController extends ViewController {
  _PanelController(super.platform);

  final savedValues = <bool>[];
  final savedOrientations = <PanelOrientationDto>[];
  final savedPageSizes = <int?>[];
  final savedEmbedded = <bool>[];

  @override
  Future<bool> saveUi({
    UiColorSchemeDto? colorScheme,
    bool? hideCandidatePanel,
  }) async {
    _updateSettings(
      hide: hideCandidatePanel ?? uiSettings!.hideCandidatePanel,
    );
    return true;
  }

  @override
  Future<bool> setThemeAdjustment(
    String key,
    Object? value, {
    bool? hideCandidatePanel,
  }) async {
    if (key == 'orientation' && value is String) {
      final next = PanelOrientationDto.values.byName(value);
      savedOrientations.add(next);
      themeAdjustments = ThemeAdjustmentsDto(
        accentColor: themeAdjustments.accentColor,
        backgroundColor: themeAdjustments.backgroundColor,
        cornerRadius: themeAdjustments.cornerRadius,
        fontFamily: themeAdjustments.fontFamily,
        fontWeight: themeAdjustments.fontWeight,
        fontSize: themeAdjustments.fontSize,
        orientation: value,
      );
      _updateSettings(
        hide: hideCandidatePanel ?? uiSettings!.hideCandidatePanel,
        orientation: next,
      );
    }
    return true;
  }

  @override
  Future<bool> saveHideCandidatePanel(bool value) async {
    savedValues.add(value);
    _updateSettings(hide: value);
    return true;
  }

  @override
  Future<bool> saveCandidatePageSize(int? size) async {
    savedPageSizes.add(size);
    candidatePageSize = size;
    notifyListeners();
    return true;
  }

  @override
  Future<bool> saveEmbedded(bool value) async {
    savedEmbedded.add(value);
    _updateSettings(hide: uiSettings!.hideCandidatePanel, embedded: value);
    return true;
  }

  void _updateSettings({
    required bool hide,
    PanelOrientationDto? orientation,
    bool? embedded,
  }) {
    final current = uiSettings!;
    final embeddedComposition = embedded ?? current.embeddedComposition;
    uiSettings = ImeUiSettingsDto(
      colorScheme: current.colorScheme,
      effectiveColorScheme: current.effectiveColorScheme,
      orientation: orientation ?? current.orientation,
      embeddedComposition: embeddedComposition,
      hideCandidatePanel: hide,
      showTrayModeIndicator: current.showTrayModeIndicator,
      effectiveEmbeddedComposition: hide || embeddedComposition,
      accentColor: current.accentColor,
      cornerRadius: current.cornerRadius,
      backgroundColor: current.backgroundColor,
      fontSize: current.fontSize,
      themeExists: current.themeExists,
      themePath: current.themePath,
      message: current.message,
    );
    notifyListeners();
  }
}

Future<void> _pumpSkin(WidgetTester tester, ViewController controller) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1200, 1000);
  addTearDown(tester.view.reset);
  addTearDown(controller.dispose);
  return _pump(tester, controller, SkinPage(controller: controller));
}

Future<void> _pump(
  WidgetTester tester,
  ViewController controller,
  Widget page,
) async {
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: FScaffold(child: page),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder.hitTestable());
  await tester.pumpAndSettle();
}

final _mode = find.byWidgetPredicate(
  (widget) => widget is Segmented<Object> && widget.label == '候选模式',
);
Object? _chosen(WidgetTester tester) =>
    tester.widget<Segmented<Object>>(_mode).value;
AppSwitch _embedded(WidgetTester tester) => tester.widget(
  find.byWidgetPredicate(
    (widget) => widget is AppSwitch && widget.label == AppStrings.embedded,
  ),
);
AppSlider _slider(WidgetTester tester, String label) =>
    tester.widget(sliderOf(label));

/// The candidate box. The other preview is the keyboard of a phone.
final _box = find.byWidgetPredicate(
  (widget) => widget is CandidatePanelPreview && !widget.keyboard,
);

void main() {
  for (final entry in {
    BridgePlatform.macOs: TargetPlatform.macOS,
    BridgePlatform.windows: TargetPlatform.windows,
    BridgePlatform.linux: TargetPlatform.linux,
  }.entries) {
    testWidgets(
      '${entry.key.name} no candidate panel mode restores panel controls',
      (tester) async {
        final controller = _PanelController(entry.key)
          .._updateSettings(
            hide: false,
            orientation: PanelOrientationDto.vertical,
          );
        await _pumpSkin(tester, controller);
        AppButton editor() =>
            tester.widget(find.widgetWithText(AppButton, '编辑主题'));
        void expectPanel(PanelOrientationDto? orientation) {
          final shown = orientation != null;
          expect(_chosen(tester), orientation ?? '隐藏');
          expect(_embedded(tester).value, !shown);
          expect(_embedded(tester).onChanged, shown ? isNotNull : isNull);
          for (final slider in [
            AppStrings.candidateFontSize,
            AppStrings.candidatePanelMaxWidth,
          ]) {
            expect(
              _slider(tester, slider).onChanged,
              shown ? isNotNull : isNull,
            );
          }
          expect(find.text('候选个数'), findsOneWidget);
          expect(_box, shown ? findsOneWidget : findsNothing);
          expect(find.text('候选框已隐藏'), shown ? findsNothing : findsOneWidget);
          // The theme is that of the phone keyboard, too.
          expect(find.byType(AccentPicker), findsOneWidget);
          expect(find.byKey(const ValueKey('skin-appearance')), findsOneWidget);
          expect(controller.uiSettings!.hideCandidatePanel, !shown);
          expect(controller.uiSettings!.embeddedComposition, isFalse);
        }

        expect(editor().onPress, isNotNull);
        await _tap(tester, find.text('候选框'));
        expect(tester.widget<Segmented<Object>>(_mode).options, const {
          PanelOrientationDto.horizontal: '横排',
          PanelOrientationDto.vertical: '竖排',
          '隐藏': '隐藏',
        });
        expectPanel(PanelOrientationDto.vertical);
        expect(
          find.text('托盘显示中英状态'),
          entry.key == BridgePlatform.windows ? findsOneWidget : findsNothing,
        );

        await _tap(tester, find.text('隐藏'));
        expectPanel(null);
        expect(
          controller.uiSettings!.orientation,
          PanelOrientationDto.vertical,
        );
        expect(controller.savedOrientations, isEmpty);
        await _tap(tester, find.text('主题'));
        expect(editor().onPress, isNotNull);

        await _tap(tester, find.text('候选框'));
        await _tap(tester, find.text('横排'));
        expect(controller.savedValues, [true]);
        expect(controller.savedOrientations, [PanelOrientationDto.horizontal]);
        expectPanel(PanelOrientationDto.horizontal);

        // Set on the skin page only. The settings link to it.
        await _pump(
          tester,
          controller,
          InputSettingsPage(controller: controller),
        );
        expect(find.text(AppStrings.englishMode), findsOneWidget);
        for (final label in [
          '候选模式',
          '候选个数',
          AppStrings.candidateFontSize,
          AppStrings.candidatePanelMaxWidth,
          AppStrings.embedded,
          '托盘显示中英状态',
        ]) {
          expect(find.text(label), findsNothing, reason: label);
        }
        expect(_box, findsNothing);
        await _tap(tester, find.text('候选设置'));
        expect(controller.activePage, AppPage.skin);
        await _pump(tester, controller, SkinPage(controller: controller));
        expectPanel(PanelOrientationDto.horizontal);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(entry.value),
    );
  }

  testWidgets(
    'macOs skin saves candidate count and retains embedded preference when hidden',
    (tester) async {
      final controller = _PanelController(BridgePlatform.macOs);
      await _pumpSkin(tester, controller);
      await _tap(tester, find.text('候选框'));
      final toggle = find.byWidgetPredicate(
        (widget) => widget is AppSwitch && widget.label == AppStrings.embedded,
      );
      AppSelect<int> pageSize() => tester.widget(find.byType(AppSelect<int>));
      expect(pageSize().options, {
        0: '跟随方案',
        for (var size = 1; size <= 10; size++) size: '$size 个',
      });
      for (final size in <int?>[10, 1, null]) {
        await _tap(tester, find.byType(AppSelect<int>));
        final option = find.text(pageSize().options[size ?? 0]!).last;
        await tester.ensureVisible(option);
        await tester.pumpAndSettle();
        await tester.tap(option);
        await tester.pumpAndSettle();
        expect(controller.candidatePageSize, size);
      }
      expect(controller.savedPageSizes, [10, 1, null]);

      await _tap(tester, toggle);
      expect(controller.savedEmbedded, [true]);
      expect(controller.uiSettings!.embeddedComposition, isTrue);

      await _tap(tester, find.text('隐藏'));
      expect(controller.uiSettings!.hideCandidatePanel, isTrue);
      expect(_embedded(tester).value, isTrue);
      expect(_embedded(tester).onChanged, isNull);
      expect(pageSize().onChanged, isNotNull);
      await _tap(tester, toggle);
      expect(controller.savedEmbedded, [true]);

      await _tap(tester, find.text('竖排'));
      expect(controller.savedValues, [true]);
      expect(controller.savedOrientations, [PanelOrientationDto.vertical]);
      expect(controller.uiSettings!.hideCandidatePanel, isFalse);
      expect(controller.uiSettings!.embeddedComposition, isTrue);
      expect(_embedded(tester).value, isTrue);
      expect(_embedded(tester).onChanged, isNotNull);

      await _tap(tester, toggle);
      expect(controller.savedEmbedded, [true, false]);
      expect(controller.uiSettings!.effectiveEmbeddedComposition, isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  for (final entry in {
    BridgePlatform.android: TargetPlatform.android,
    BridgePlatform.ios: TargetPlatform.iOS,
  }.entries) {
    testWidgets('${entry.key.name} omits no candidate panel mode', (
      tester,
    ) async {
      await _pumpSkin(tester, ViewController(entry.key));
      expect(find.text('候选框'), findsNothing);
      for (final tab in ['主题', '键盘', '声音与触感']) {
        await _tap(tester, find.text(tab));
        expect(_mode, findsNothing);
        expect(find.text(AppStrings.embedded), findsNothing);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(entry.value));
  }
}
