import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/settings/android_settings.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart' show AppButton;
import 'package:keytao/src/ui/features/skin/color_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_library.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/widgets.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart' show byLabel;
import 'view_fixture.dart';

class _EditingController extends ViewController {
  _EditingController(super.platform);
  String? savedAccent;
  final keyboardPatches = <Map<String, Object>>[];
  @override
  Future<bool> saveUi({
    UiColorSchemeDto? colorScheme,
    PanelOrientationDto? orientation,
    bool? hideCandidatePanel,
    String? accentColor,
    double? cornerRadius,
    bool resetCornerRadius = false,
    String? backgroundColor,
    double? fontSize,
  }) async {
    savedAccent = accentColor;
    return true;
  }

  @override
  Future<bool> saveAndroid(Map<String, Object> patch) async {
    keyboardPatches.add(patch);
    androidSettings = patchAndroidSettings(androidSettings!, patch);
    notifyListeners();
    return true;
  }
}

class _ThemePresetApi implements RustLibApi {
  String current = 'default';
  final motionChanges = <bool>[];
  final copied = <String>[];

  @override
  Future<String> crateApiCoreDuplicateTheme({required String id}) async {
    copied.add(id);
    return 'my.copy';
  }

  @override
  Future<ThemeExportDto> crateApiCoreExportTheme({required String id}) async =>
      ThemeExportDto(
        id: id,
        fileName: '$id.json',
        json: '{}',
        shareString: '',
        useFile: true,
      );

  @override
  Future<void> crateApiCoreSetReduceMotion({required bool enabled}) async {
    motionChanges.add(enabled);
  }

  @override
  Future<List<ThemeSummaryDto>> crateApiCoreGetThemeLibrary() async => [
    for (final (id, name) in [('default', '默认'), ('mint', '薄荷')])
      ThemeSummaryDto(
        id: id,
        name: name,
        builtIn: true,
        category: 'solid',
        current: id == current,
        light: const ThemePreviewColorsDto(
          background: '#FFFFFFFF',
          foreground: '#101010FF',
          accent: '#178E73FF',
        ),
        dark: const ThemePreviewColorsDto(
          background: '#101010FF',
          foreground: '#FFFFFFFF',
          accent: '#178E73FF',
        ),
      ),
  ];

  @override
  Future<void> crateApiCoreApplyTheme({required String id}) async {
    current = id;
  }

  @override
  Future<ImeUiSettingsDto> crateApiCoreGetImeUiSettings() async =>
      const ImeUiSettingsDto(
        colorScheme: UiColorSchemeDto.dark,
        effectiveColorScheme: EffectiveColorSchemeDto.dark,
        orientation: PanelOrientationDto.horizontal,
        embeddedComposition: false,
        hideCandidatePanel: false,
        showTrayModeIndicator: true,
        effectiveEmbeddedComposition: false,
        accentColor: '#178E73',
        accentColorOverride: '#178E73',
        fontSize: 18,
        backgroundColor: '',
        themeExists: true,
        message: '',
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThemeMenuController extends ViewController {
  _ThemeMenuController() : super(BridgePlatform.macOs);
  final hidden = <String>{};
  final exports = <String>[];

  @override
  Set<String> hiddenThemePresets() => {...hidden};

  @override
  Future<void> setThemePresetHidden(String id, {required bool hidden}) async {
    if (hidden) {
      this.hidden.add(id);
    } else {
      this.hidden.remove(id);
    }
  }

  @override
  Future<void> shareThemeFile(ThemeExportDto theme) async =>
      exports.add(theme.id);
}

Future<void> _pump(WidgetTester tester, ViewController c, Size size) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(c.dispose);
  const channel = MethodChannel('ink.rea.keytao/window');
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    channel,
    (_) async => null,
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      null,
    ),
  );
  await tester.pumpWidget(
    KeyTaoApp(
      controller: c,
      initialOnboarding: const OnboardingDto(completed: true),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('theme card menus act on the selected card without applying it', (tester) async {
    final api = _ThemePresetApi();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    final controller = _ThemeMenuController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(
          child: SingleChildScrollView(
            child: ThemeLibrarySection(
              controller: controller,
              quickSwitch: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }
    const action = byLabel;
    await tap(action('默认 主题操作'));
    await tap(find.text('复制'));
    await tap(action('薄荷 主题操作'));
    await tap(find.text('复制'));
    expect(api.copied, ['default', 'mint']);
    await tap(action('薄荷 主题操作'));
    await tap(find.text('导出'));
    expect(controller.exports, ['mint']);
    await tap(action('薄荷 主题操作'));
    await tap(find.text('移出主题库'));
    // Asks first.
    expect(find.text('移出内置主题'), findsOneWidget);
    expect(controller.hidden, isEmpty);
    await tap(find.widgetWithText(AppButton, '移出主题库'));
    expect(controller.hidden, {'mint'});
    expect(action('薄荷 主题操作'), findsNothing);
    await tap(action('主题库操作'));
    await tap(find.text('恢复 薄荷'));
    expect(action('薄荷 主题操作'), findsOneWidget);
    expect(api.current, 'default');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'settings motion setting keeps the navigator and honors system preference',
    (tester) async {
      final api = _ThemePresetApi();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final c = ViewController(BridgePlatform.ios)
        ..activePage = AppPage.settings;
      await _pump(tester, c, const Size(390, 844));
      final navigator = find.byType(Navigator);
      final original = tester.state<NavigatorState>(navigator);
      bool effective() =>
          MediaQuery.disableAnimationsOf(tester.element(navigator));
      final setting = find.ancestor(
        of: find.text('减少动画'),
        matching: find.byType(SwitchSetting),
      );
      final toggle = find.descendant(
        of: setting,
        matching: find.byType(FSwitch),
      );

      expect(find.text('显示网站'), findsNothing);
      expect(c.reduceMotion, isFalse);
      expect(effective(), isFalse);
      await tester.ensureVisible(toggle);
      await tester.pump();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(c.reduceMotion, isTrue);
      expect(effective(), isTrue);
      expect(tester.state<NavigatorState>(navigator), same(original));

      final dispatcher = tester.binding.platformDispatcher;
      dispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(c.reduceMotion, isFalse);
      expect(effective(), isTrue);
      expect(api.motionChanges, [true, false]);
      expect(tester.state<NavigatorState>(navigator), same(original));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('applying a keyboard theme leaves the app colors alone', (
    tester,
  ) async {
    final api = _ThemePresetApi();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    final controller = ViewController(BridgePlatform.ios)
      ..activePage = AppPage.skin;
    await _pump(tester, controller, const Size(390, 844));
    final library = find.byType(ThemeLibrarySection);
    final originalContext = tester.element(library);
    expect(
      AppPalette.of(originalContext),
      same(AppPalette.resolve(Brightness.light)),
    );
    final mint = find.descendant(of: library, matching: find.text('薄荷'));
    await tester.ensureVisible(mint);
    await tester.pump();
    await tester.tap(mint);
    await tester.pumpAndSettle();
    expect(api.current, 'mint');
    expect(controller.uiSettings?.accentColor, '#178E73');
    final context = tester.element(library);
    // The mock saves 外观 = dark along with the theme; only that shows.
    expect(
      AppPalette.of(context),
      same(AppPalette.resolve(Brightness.dark)),
    );
    expect(context.theme.colors.primary, ChromeAccent.defaultColor);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  for (final size in [const Size(400, 860), const Size(1000, 760)]) {
    testWidgets('changelog and operation log dialogs at $size', (tester) async {
      final c = ViewController(BridgePlatform.macOs)
        ..activePage = AppPage.input;
      await _pump(tester, c, size);
      final more = find.descendant(
        of: find.byKey(const ValueKey('scheme-package-keytao')),
        matching: find.byIcon(AppIcons.dots),
      );
      await tester.ensureVisible(more);
      await tester.pump();
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text(AppStrings.changelog));
      await tester.pumpAndSettle();
      expect(find.byType(FDialog), findsOneWidget);
      expect(find.text(c.changelogBody!), findsOneWidget);
      await tester.tap(find.text(AppStrings.close));
      await tester.pumpAndSettle();
      final logs = find.descendant(of: find.byKey(const PageStorageKey('ime')), matching: find.text(AppStrings.operationLogCount(c.operationLogCount)));
      await tester.ensureVisible(logs);
      await tester.pump();
      await tester.tap(logs);
      await tester.pumpAndSettle();
      expect(find.text(AppStrings.operationLogs), findsOneWidget);
      await tester.tap(find.text(AppStrings.clearOperationLogs));
      await tester.pumpAndSettle();
      expect(c.operationLogs, isEmpty);
      expect(find.text(AppStrings.noLogs), findsOneWidget);
      await tester.tap(find.text(AppStrings.close));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets('custom color rejects invalid hex and applies uppercase RGB', (
    tester,
  ) async {
    final c = _EditingController(BridgePlatform.macOs)
      ..activePage = AppPage.skin;
    await _pump(tester, c, const Size(720, 520));
    final picker = find.descendant(
      of: find.byType(AccentPicker, skipOffstage: false),
      matching: find.byIcon(AppIcons.colorPicker, skipOffstage: false),
      skipOffstage: false,
    );
    await tester.ensureVisible(picker);
    await tester.pumpAndSettle();
    await tester.tap(picker);
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byKey(const ValueKey('theme-color-popup')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(field, '#GGGGGG');
    await tester.pump();
    expect(
      tester
          .widget<AppButton>(
            find.widgetWithText(AppButton, AppStrings.apply),
          )
          .onPress,
      isNull,
    );
    await tester.enterText(field, '#ab12ef');
    await tester.pump();
    await tester.tap(find.text(AppStrings.apply));
    await tester.pumpAndSettle();
    expect(c.savedAccent, '#AB12EF');
    expect(field, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'mobile keyboard height commits a five percent step after dragging',
    (tester) async {
      final c = _EditingController(BridgePlatform.android)..activePage = AppPage.settings;
      await _pump(tester, c, const Size(400, 860));
      final row = find.widgetWithText(SliderSetting, AppStrings.keyboardHeight);
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      final slider = find.descendant(of: row, matching: find.byType(FSlider));
      final rect = tester.getRect(slider);
      final gesture = await tester.startGesture(
        Offset(rect.left + rect.width / 3, rect.center.dy),
      );
      await gesture.moveTo(
        Offset(rect.left + rect.width * .73, rect.center.dy),
      );
      await tester.pump();
      expect(c.keyboardPatches, isEmpty);
      await gesture.up();
      await tester.pumpAndSettle();
      final value = c.keyboardPatches.single['keyboardHeightScale'] as double;
      expect(value, inInclusiveRange(85, 130));
      expect(value % 5, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('mobile phrases editor adds removes and reorders before saving', (
    tester,
  ) async {
    final c = _EditingController(BridgePlatform.android)
      ..activePage = AppPage.library;
    await _pump(tester, c, const Size(400, 860));
    final row = find.widgetWithText(SettingRow, AppStrings.phrases);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: row, matching: find.text('编辑')));
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byType(FDialog),
      matching: find.byType(EditableText),
    );
    await tester.enterText(field, '自定义');
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();
    tester
        .widget<ReorderableListView>(find.byType(ReorderableListView))
        .onReorderItem!(5, 0);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('移除短语').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(c.keyboardPatches.single['phrases'], [
      '谢谢',
      '好的',
      '收到',
      '稍等',
      '我在路上',
    ]);
    expect(find.byType(FDialog), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('clipboard controls follow history and suggestion switches', (
    tester,
  ) async {
    final c = _EditingController(BridgePlatform.android)..activePage = AppPage.settings;
    await _pump(tester, c, const Size(400, 860));
    SwitchSetting toggle(String label) =>
        tester.widget<SwitchSetting>(find.widgetWithText(SwitchSetting, label));
    SliderSetting slider(String label) =>
        tester.widget<SliderSetting>(find.widgetWithText(SliderSetting, label));
    for (final label in [
      AppStrings.clipboardHistoryEnabled,
      AppStrings.clipboardSuggestionEnabled,
      AppStrings.clipboardReturnAfterPaste,
      AppStrings.clipboardHideSensitive,
    ]) {
      expect(toggle(label).onChanged, isNotNull);
      expect(toggle(label).hint, isNull);
    }
    expect(slider(AppStrings.clipboardHistoryLimit).onChanged, isNotNull);
    expect(
      slider(AppStrings.clipboardSuggestionTimeoutSec).onChanged,
      isNotNull,
    );

    toggle(AppStrings.clipboardHistoryEnabled).onChanged!(false);
    await tester.pumpAndSettle();
    expect(toggle(AppStrings.clipboardHistoryEnabled).onChanged, isNotNull);
    expect(toggle(AppStrings.clipboardSuggestionEnabled).onChanged, isNull);
    expect(toggle(AppStrings.clipboardReturnAfterPaste).onChanged, isNull);
    expect(toggle(AppStrings.clipboardHideSensitive).onChanged, isNull);
    expect(slider(AppStrings.clipboardHistoryLimit).onChanged, isNull);
    expect(slider(AppStrings.clipboardSuggestionTimeoutSec).onChanged, isNull);
    expect(c.androidSettings!.clipboardHideSensitive, isTrue);

    toggle(AppStrings.clipboardHistoryEnabled).onChanged!(true);
    await tester.pumpAndSettle();
    toggle(AppStrings.clipboardSuggestionEnabled).onChanged!(false);
    await tester.pumpAndSettle();
    expect(slider(AppStrings.clipboardSuggestionTimeoutSec).onChanged, isNull);
    expect(slider(AppStrings.clipboardHistoryLimit).onChanged, isNotNull);
    expect(toggle(AppStrings.clipboardReturnAfterPaste).onChanged, isNotNull);
    expect(toggle(AppStrings.clipboardHideSensitive).onChanged, isNotNull);
    expect(c.androidSettings!.clipboardSuggestionTimeoutSec, 30);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
