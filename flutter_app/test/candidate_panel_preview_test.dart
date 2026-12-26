import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/candidate_panel_preview.dart';
import 'package:keytao/src/ui/color_picker.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/settings.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/theme_editor.dart';
import 'package:keytao/src/ui/widgets.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _PreviewController extends ViewController {
  _PreviewController([super.platform = BridgePlatform.macOs]);

  final savedFonts = <double>[];
  Completer<bool>? saveGate;

  void updateSettings({
    UiColorSchemeDto? colorScheme,
    PanelOrientationDto? orientation,
    String? accentColor,
    double? cornerRadius,
    bool resetCornerRadius = false,
    String? backgroundColor,
    double? fontSize,
  }) {
    final current = uiSettings!;
    uiSettings = ImeUiSettingsDto(
      colorScheme: colorScheme ?? current.colorScheme,
      effectiveColorScheme: current.effectiveColorScheme,
      orientation: orientation ?? current.orientation,
      embeddedComposition: current.embeddedComposition,
      hideCandidatePanel: current.hideCandidatePanel,
      showTrayModeIndicator: current.showTrayModeIndicator,
      effectiveEmbeddedComposition: current.effectiveEmbeddedComposition,
      accentColor: accentColor ?? current.accentColor,
      cornerRadius: resetCornerRadius
          ? null
          : cornerRadius ?? current.cornerRadius,
      backgroundColor: backgroundColor ?? current.backgroundColor,
      fontSize: fontSize ?? current.fontSize,
      themeExists: current.themeExists,
      themePath: current.themePath,
      message: current.message,
    );
    notifyListeners();
  }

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
    if (fontSize != null) savedFonts.add(fontSize);
    if (saveGate != null) await saveGate!.future;
    updateSettings(
      colorScheme: colorScheme,
      orientation: orientation,
      accentColor: accentColor,
      cornerRadius: cornerRadius,
      resetCornerRadius: resetCornerRadius,
      backgroundColor: backgroundColor,
      fontSize: fontSize,
    );
    return true;
  }

  @override
  Future<Map<String, dynamic>> updateThemeEditor({
    required String target,
    required String path,
    Object? value,
  }) async {
    if (path == 'pc.font.size' && value is num) {
      savedFonts.add(value.toDouble());
    }
    if (saveGate != null) await saveGate!.future;
    switch (path) {
      case 'common.accentColor':
        updateSettings(accentColor: value as String? ?? '#3B73D9');
      case 'common.backgroundColor':
        updateSettings(backgroundColor: value as String? ?? '');
      case 'common.cornerRadius':
        updateSettings(
          cornerRadius: (value as num?)?.toDouble(),
          resetCornerRadius: value == null,
        );
      case 'pc.font.size':
        updateSettings(fontSize: (value as num?)?.toDouble() ?? 20);
      case 'pc.panel.orientation':
        updateSettings(
          orientation: PanelOrientationDto.values.byName(value as String),
        );
    }
    return getThemeEditor();
  }
}

final _panel = find.byKey(const ValueKey('candidate-panel-preview'));
final _candidates = find.byKey(const ValueKey('candidate-preview-candidates'));
final _firstText = find.byKey(const ValueKey('candidate-preview-text-0'));
Finder _pcText(String text) => find.descendant(
  of: find.byType(CandidatePanelPreview),
  matching: find.text(text),
);

void _narrowScreen(WidgetTester tester) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(400, 860);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpSettings(
  WidgetTester tester,
  ViewController controller, {
  bool appearance = false,
}) async {
  _narrowScreen(tester);
  addTearDown(controller.dispose);
  await tester.pumpWidget(_settingsWidget(controller, appearance: appearance));
  await tester.pumpAndSettle();
}

Widget _settingsWidget(ViewController controller, {required bool appearance}) =>
    KeyTaoTheme(
      platform: controller.info.platform,
      home: FScaffold(
        child: SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: ListenableBuilder(
              listenable: controller,
              builder: (_, _) => appearance
                  ? SettingsCard.skin(controller: controller)
                  : SettingsCard(
                      controller: controller,
                      hero: const SizedBox.shrink(),
                    ),
            ),
          ),
        ),
      ),
    );

Color? _panelColor(WidgetTester tester) =>
    (tester.widget<Container>(_panel).decoration as BoxDecoration).color;

Future<void> _capture(WidgetTester tester, String name) async {
  const directory = String.fromEnvironment('CANDIDATE_PREVIEW_SCREENSHOT_DIR');
  if (directory.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('candidate-preview-image')),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(directory).create(recursive: true);
      await File('$directory/$name.png').writeAsBytes(
        bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  });
}

void main() {
  var screenshotFontAvailable = false;
  setUpAll(() async {
    const directory = String.fromEnvironment(
      'CANDIDATE_PREVIEW_SCREENSHOT_DIR',
    );
    if (directory.isEmpty) return;
    for (final path in [
      '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
      '/System/Library/Fonts/PingFang.ttc',
      '/System/Library/Fonts/Hiragino Sans GB.ttc',
    ]) {
      final file = File(path);
      if (!file.existsSync()) continue;
      await (FontLoader(
        'CandidatePreviewScreenshot',
      )..addFont(file.readAsBytes().then(ByteData.sublistView))).load();
      screenshotFontAvailable = true;
      break;
    }
  });

  testWidgets(
    'mode hint previews glass and crops wallpaper at its original scale',
    (tester) async {
      final controller = _PreviewController();
      addTearDown(controller.dispose);
      final root = Directory.systemTemp.createTempSync('keytao-mode-backdrop-');
      addTearDown(() => root.deleteSync(recursive: true));
      Directory('${root.path}/theme-backgrounds').createSync();
      File('../docs/themes/recipes/theme-backgrounds/ink-mist.png')
          .copySync('${root.path}/theme-backgrounds/ink-mist.png');
      final theme = controller.resolveCandidatePanelPreview(
        colorScheme: UiColorSchemeDto.light,
        accentColor: '#3B73D9',
        fontSize: 20,
        systemDark: false,
      );
      theme['panel']['material'] = 'liquid';
      Widget preview() => KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(
          child: Center(
            child: ModeHintBadge(theme: theme, userRoot: root.path),
          ),
        ),
      );
      await tester.pumpWidget(preview());
      final material = find.descendant(
        of: find.byType(ModeHintBadge),
        matching: find.byType(BackdropFilter),
      );
      expect(material, findsOneWidget);

      theme['panel']['backgroundImage'] = 'ink-mist';
      await tester.pumpWidget(preview());
      final wallpaper = find.descendant(
        of: find.byType(ModeHintBadge),
        matching: find.byType(Image),
      );
      expect(tester.widget<Image>(wallpaper).fit, BoxFit.none);
      expect(material, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('accent parsing falls back safely for invalid settings', () {
    expect(parseAccentColor('#ab12ef'), const Color(0xFFAB12EF));
    for (final value in ['', '#', '#GGGGGG', 'invalid']) {
      expect(parseAccentColor(value), const Color(0xFF3B73D9));
    }
  });

  testWidgets(
    'editing RGB and opacity independently preserves the other channels',
    (tester) async {
      _narrowScreen(tester);
      final previews = <String>[];
      String? saved;
      var outsidePresses = 0;
      var cancels = 0;
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: Column(
              children: [
                FButton(
                  onPress: () => outsidePresses++,
                  child: const Text('其他控件'),
                ),
                ThemeColorPicker(
                  initial: '#10203080',
                  title: '颜色',
                  onPreview: previews.add,
                  onApply: (value) => saved = value,
                  onCancel: () => cancels++,
                  builder: (open) =>
                      FButton(onPress: open, child: const Text('选色')),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('选色'));
      await tester.pumpAndSettle();
      final hex = find.descendant(
        of: find.byKey(const ValueKey('theme-color-popup')),
        matching: find.byType(EditableText),
      );
      for (final (input, expected) in [
        ('#abc', '#AABBCC80'),
        ('#22446633', '#22446633'),
        ('#abcdef', '#ABCDEF33'),
        ('transparent', '#ABCDEF00'),
      ]) {
        await tester.enterText(hex, input);
        await tester.pump();
        expect(previews.last, expected);
      }
      final slider = find
          .descendant(
            of: find.byKey(const ValueKey('theme-color-popup')),
            matching: find.byType(FSlider),
          )
          .last;
      await tester.ensureVisible(slider);
      final bounds = tester.getRect(slider);
      await tester.tapAt(bounds.center);
      await tester.pumpAndSettle();
      expect(previews.last, startsWith('#ABCDEF'));
      expect(parseAccentColor(previews.last).a, closeTo(0.5, 0.03));
      await tester.tap(find.text(AppStrings.apply));
      await tester.pumpAndSettle();
      expect(saved, previews.last);
      await tester.tap(find.text('选色'));
      await tester.pumpAndSettle();
      expect(hex, findsOneWidget);
      await tester.tap(find.text('其他控件'));
      await tester.pumpAndSettle();
      expect(outsidePresses, 1);
      expect(cancels, 1);
      expect(hex, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop and keyboard images use their own resolved background alpha once',
    (tester) async {
      final controller = ViewController(BridgePlatform.macOs);
      addTearDown(controller.dispose);
      final root = Directory.systemTemp.createTempSync('keytao-theme-preview-');
      addTearDown(() => root.deleteSync(recursive: true));
      final theme = controller.resolveCandidatePanelPreview(
        colorScheme: UiColorSchemeDto.light,
        accentColor: '#3B73D9',
        fontSize: 20,
        systemDark: false,
      );
      theme['panel']['backgroundImage'] = 'ink-mist';
      theme['panel']['background']['alpha'] = 153;
      theme['mobile']['keyboard']['backgroundImage'] = 'tidal-blue';
      theme['mobile']['keyboard']['background']['alpha'] = 64;
      theme['mobile']['keyboard']['backgroundOpacity'] = 0.5;
      for (final (keyboard, id, alpha) in [
        (false, 'ink-mist', 153),
        (true, 'tidal-blue', 64),
      ]) {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.macOs,
            home: FScaffold(
              child: CandidatePanelPreview(
                theme: theme,
                userRoot: root.path,
                keyboard: keyboard,
                showPreedit: false,
              ),
            ),
          ),
        );
        final background = tester.widget<Image>(
          find.byWidgetPredicate((w) => w is Image && w.image is FileImage),
        );
        expect(
          (background.image as FileImage).file.path,
          '${root.path}/theme-backgrounds/$id.png',
        );
        expect(background.fit, BoxFit.cover);
        expect(background.opacity!.value, closeTo(alpha / 255, 0.001));
        expect(
          tester
              .widgetList<Opacity>(
                find.descendant(
                  of: find.byType(CandidatePanelPreview),
                  matching: find.byType(Opacity),
                ),
              )
              .where((w) => w.opacity == alpha / 255),
          isEmpty,
        );
      }
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'preview cache refreshes after a theme action with the same settings',
    () async {
      final controller = ViewController(BridgePlatform.macOs);
      addTearDown(controller.dispose);
      final settings = controller.uiSettings!;
      Map<String, dynamic> preview({
        UiColorSchemeDto? scheme,
        bool dark = false,
      }) =>
          controller.cachedCandidatePanelPreview(
            colorScheme: scheme ?? settings.colorScheme,
            accentColor: settings.accentColor,
            cornerRadius: settings.cornerRadius,
            backgroundColor: settings.backgroundColor,
            fontSize: settings.fontSize,
            systemDark: dark,
          );

      final light = preview();
      final dark = preview(dark: true);
      final dayPreview = preview(scheme: UiColorSchemeDto.light);
      final nightPreview = preview(scheme: UiColorSchemeDto.dark);
      expect(dark, isNot(same(light)));
      expect(preview(), same(light));
      expect(preview(scheme: UiColorSchemeDto.light), same(dayPreview));
      expect(preview(scheme: UiColorSchemeDto.dark), same(nightPreview));
      await controller.themeLibraryAction(() async {
        expect(preview(), same(light));
        expect(preview(dark: true), same(dark));
      });
      expect(controller.uiSettings, same(settings));
      expect(preview(), isNot(same(light)));
    },
  );

  testWidgets('below-comment previews align horizontal candidates at the top', (
    tester,
  ) async {
    _narrowScreen(tester);
    final controller = ViewController(BridgePlatform.macOs);
    addTearDown(controller.dispose);
    final theme = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 20,
      systemDark: false,
    );
    theme['candidate']['commentPosition'] = 'below';
    theme['mobile']['candidateBar']['commentPosition'] = 'below';
    theme['font']['commentSize'] = 18.0;
    theme['mobile']['candidateBar']['commentFontSize'] = 19.0;

    for (final (keyboard, orientation) in [
      (false, PanelOrientationDto.horizontal),
      (false, PanelOrientationDto.vertical),
      (true, PanelOrientationDto.horizontal),
    ]) {
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: CandidatePanelPreview(
              theme: theme,
              orientation: orientation,
              showPreedit: false,
              candidateCount: 2,
              candidates: const [
                (text: '词条', comment: '测试注释'),
                (text: '无注释', comment: ''),
              ],
              keyboard: keyboard,
              editorPreview: keyboard,
              highlightPath: keyboard
                  ? 'mobile.candidateBar.commentFontSize'
                  : 'pc.font.commentSize',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final label = tester.getRect(find.text('1.'));
      final word = tester.getRect(find.text('词条'));
      final comment = tester.getRect(find.text('测试注释'));
      expect(label.right, lessThanOrEqualTo(word.left));
      expect(comment.left, closeTo(word.left, 0.1));
      expect(comment.top, greaterThanOrEqualTo(word.bottom));
      expect(
        tester.widget<Text>(find.text('测试注释')).style?.fontSize,
        keyboard ? 19 : 18,
      );
      expect(
        find.ancestor(
          of: find.text('测试注释'),
          matching: find.byWidgetPredicate((widget) {
            if (widget is! DecoratedBox) return false;
            final decoration = widget.decoration;
            if (decoration is! BoxDecoration) return false;
            final border = decoration.border;
            return border is Border &&
                border.top.color == const Color(0xFFE02020) &&
                border.top.width == 0.5;
          }),
        ),
        findsOneWidget,
      );
      if (orientation == PanelOrientationDto.horizontal) {
        expect(tester.getTopLeft(find.text('无注释')).dy, closeTo(word.top, 0.1));
        expect(tester.getTopLeft(find.text('2.')).dy, closeTo(label.top, 0.1));
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('phone preview matches the full docked keyboard height', (
    tester,
  ) async {
    _narrowScreen(tester);
    final controller = ViewController(BridgePlatform.android)
      ..uiSettings = null
      ..candidatePageSize = 3;
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.android,
        home: FScaffold(
          child: SingleChildScrollView(
            child: SettingsCard(
              controller: controller,
              hero: const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final key in 'qwertyuiopasdfghjkl⇧zxcvbnm⌫'.split('')) {
      expect(find.byKey(ValueKey('keyboard-preview-key-$key')), findsOneWidget);
    }
    for (final label in ['123', '，', '空格', '。', '换行']) {
      expect(
        find.byKey(ValueKey('keyboard-preview-key-$label')),
        findsOneWidget,
      );
    }
    final keyboard = find.byKey(const ValueKey('mobile-keyboard-preview'));
    final viewport = find.byKey(
      const ValueKey('mobile-keyboard-preview-viewport'),
    );
    final first = find.byKey(const ValueKey('keyboard-preview-key-q'));
    final second = find.byKey(const ValueKey('keyboard-preview-key-a'));
    final third = find.byKey(const ValueKey('keyboard-preview-key-z'));
    expect(viewport, findsNothing);
    final bounds = tester.getRect(keyboard);
    expect(tester.getSize(keyboard).height, 318); // The fixture configures 266 dp plus a 52 dp bar.
    expect(tester.getRect(first).bottom, lessThan(bounds.bottom));
    expect(tester.getRect(second).bottom, lessThan(bounds.bottom));
    expect(tester.getRect(third).bottom, lessThan(bounds.bottom));
    expect(
      tester
          .getRect(find.byKey(const ValueKey('keyboard-preview-key-空格')))
          .bottom,
      lessThan(bounds.bottom),
    );
    expect(
      find.descendant(of: keyboard, matching: find.text('1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: keyboard, matching: find.text('@')),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel('KeyTao 键盘预览，键道6，静态展示'), findsOneWidget);
    tester.view.physicalSize = const Size(360, 667);
    await tester.pumpWidget(KeyTaoTheme(
      platform: BridgePlatform.android,
      home: FScaffold(
        child: CandidatePanelPreview(
          theme: controller.resolveCandidatePanelPreview(
            colorScheme: UiColorSchemeDto.light,
            accentColor: '#3B73D9',
            fontSize: 20,
            systemDark: false,
          ),
          showPreedit: false,
          keyboard: true,
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('mobile-candidate-bar-preview')),
      findsNothing,
    );
    expect(tester.getSize(keyboard).height, 252);
    tester.view.physicalSize = const Size(667, 360);
    await tester.pumpAndSettle();
    expect(tester.getSize(keyboard).height, 198);
    tester.view.physicalSize = const Size(820, 1180);
    await tester.pumpAndSettle();
    expect(tester.getSize(keyboard).height, 324);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
    'mobile editor exposes the full keyboard and precise edit fields',
    (tester) async {
      _narrowScreen(tester);
      final controller = ViewController(BridgePlatform.ios);
      addTearDown(controller.dispose);
      final theme = controller.resolveCandidatePanelPreview(
        colorScheme: UiColorSchemeDto.light,
        accentColor: '#3B73D9',
        fontSize: 20,
        systemDark: false,
      );
      final fields = <String>[];
      Future<void> show({String? highlighted}) => tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.ios,
          home: FScaffold(
            child: Align(
              alignment: Alignment.topCenter,
              child: CandidatePanelPreview(
                theme: theme,
                showPreedit: false,
                keyboard: true,
                editorPreview: true,
                highlightPath: highlighted,
                onEditField: fields.add,
              ),
            ),
          ),
        ),
      );
      await show();
      await tester.pumpAndSettle();
      final space = find.byKey(const ValueKey('keyboard-preview-key-空格'));
      final keyboard = find.byKey(const ValueKey('mobile-keyboard-preview'));
      expect(tester.getSize(keyboard).height, 280);
      expect(
        tester.getRect(space).bottom,
        lessThan(tester.getRect(keyboard).bottom),
      );
      expect(
        find.byKey(const ValueKey('mobile-keyboard-preview-viewport')),
        findsNothing,
      );
      await tester.tapAt(tester.getRect(space).topLeft + const Offset(8, 8));
      await tester.tap(find.text('KeyTao'));
      await tester.tap(find.byIcon(AppIcons.gridDots));
      await show(highlighted: 'mobile.candidateBar.background');
      await tester.pumpAndSettle();
      await tester.tap(find.text('zhè'));
      expect(fields, [
        'mobile.keyboard.keyTypes.space.background',
        'mobile.keyboard.keyTypes.space.foreground',
        'mobile.keyboard.toolbar.foreground',
        'mobile.candidateBar.selectedCommentColor',
      ]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('phone home preview follows Auto and explicit appearance', (
    tester,
  ) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    final controller = _PreviewController(BridgePlatform.android)
      ..updateSettings(colorScheme: UiColorSchemeDto.auto);
    await _pumpSettings(tester, controller);
    final keyboard = find.byKey(const ValueKey('mobile-keyboard-preview'));
    Color? background() =>
        (tester.widget<Container>(keyboard).decoration as BoxDecoration).color;
    final light = background();
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();
    expect(background(), isNot(light));
    controller.updateSettings(colorScheme: UiColorSchemeDto.light);
    await tester.pumpAndSettle();
    expect(background(), light);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('home and editor both use the resolved custom keyboard rows', (
    tester,
  ) async {
    final controller = ViewController(
      BridgePlatform.android,
      keyboardLayoutJson: '''{
        "horizontalGap": 8,
        "rows": [
          [{"label":"宽","weight":2,"hint":"①"},{"label":"窄"}],
          [{"label":"次"}],
          [{"label":"底"}]
        ]
      }''',
    );
    await _pumpSettings(tester, controller);
    final wide = find.byKey(const ValueKey('keyboard-preview-key-宽'));
    final narrow = find.byKey(const ValueKey('keyboard-preview-key-窄'));
    void expectLayout() {
      expect(
        find.byKey(const ValueKey('keyboard-preview-key-q')),
        findsNothing,
      );
      expect(find.text('①'), findsOneWidget);
      expect(find.text('底'), findsOneWidget);
      expect(
        tester.getSize(wide).width,
        closeTo(2 * tester.getSize(narrow).width, 0.01),
      );
    }

    expectLayout();

    final theme = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 20,
      systemDark: false,
    );
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.android,
        home: FScaffold(
          child: Align(
            alignment: Alignment.topCenter,
            child: CandidatePanelPreview(
              theme: theme,
              showPreedit: false,
              editorPreview: true,
              keyboard: true,
              keyboardSettings: controller.androidSettings,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expectLayout();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  for (final orientation in PanelOrientationDto.values) {
    testWidgets('real candidates and page size render in ${orientation.name}', (
      tester,
    ) async {
      final controller = _PreviewController()
        ..candidatePreviewPageSize = 4
        ..candidatePreviewCandidates = const [
          (text: '方案首选', comment: '~real'),
          (text: '第二词', comment: '词典注释'),
          (text: '第三词', comment: ''),
          (text: '第四词', comment: '🙂'),
          (text: '第五词', comment: 'fifth'),
        ]
        ..updateSettings(orientation: orientation);
      await _pumpSettings(tester, controller, appearance: true);
      expect(_pcText('方案首选'), findsOneWidget);
      expect(_pcText('~real'), findsOneWidget);
      expect(_pcText('词典注释'), findsOneWidget);
      expect(_pcText('🙂'), findsOneWidget);
      expect(_pcText('这'), findsNothing);
      expect(
        find.byKey(const ValueKey('candidate-preview-text-3')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('candidate-preview-text-4')),
        findsNothing,
      );
      expect(
        tester.widget<Flex>(_candidates).direction,
        orientation == PanelOrientationDto.vertical
            ? Axis.vertical
            : Axis.horizontal,
      );

      controller.candidatePageSize = 2;
      controller.updateSettings();
      await tester.pumpAndSettle();
      expect(_pcText('第二词'), findsOneWidget);
      expect(_pcText('第三词'), findsNothing);
      expect(
        find.byKey(const ValueKey('candidate-preview-text-2')),
        findsNothing,
      );

      controller.candidatePageSize = null;
      controller.candidatePreviewPageSize = 12;
      controller.candidatePreviewCandidates = controller
          .candidatePreviewCandidates
          .take(2)
          .toList();
      controller.updateSettings();
      await tester.pumpAndSettle();
      expect(_pcText('第二词'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('candidate-preview-text-2')),
        findsNothing,
      );
      expect(_pcText('‹'), findsNothing);
      expect(_pcText('›'), findsNothing);
      expect(_pcText('支'), findsNothing);
      final stage = find.byKey(const ValueKey('candidate-preview-stage'));
      expect(tester.getCenter(_panel), tester.getCenter(stage));
      tester.view.physicalSize = const Size(1000, 860);
      await tester.pumpAndSettle();
      expect(tester.getCenter(_panel), tester.getCenter(stage));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('candidate count updates live in ${orientation.name}', (
      tester,
    ) async {
      final controller = _PreviewController()
        ..updateSettings(orientation: orientation);
      await _pumpSettings(tester, controller, appearance: true);
      final fullWidth = tester.getSize(_panel).width;
      for (final count in <int?>[
        null,
        ...List.generate(10, (i) => i + 1),
        null,
      ]) {
        controller.candidatePageSize = count;
        controller.updateSettings();
        await tester.pumpAndSettle();
        final expected = count ?? 6;
        for (var index = 0; index < 10; index++) {
          expect(
            find.byKey(ValueKey('candidate-preview-text-$index')),
            index < expected ? findsOneWidget : findsNothing,
          );
        }
        expect(find.text('›'), expected < 10 ? findsOneWidget : findsNothing);
        if (expected == 1) {
          expect(tester.getSize(_panel).width, lessThan(fullWidth));
        }
        expect(tester.takeException(), isNull);
      }
      expect(
        [
          for (var index = 0; index < 6; index++)
            tester
                .widget<Text>(
                  find.byKey(ValueKey('candidate-preview-text-$index')),
                )
                .data,
        ],
        ['这', '之', '支', '只能', '服从', '中国'],
      );
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  for (final width in [400.0, 1440.0]) {
    testWidgets(
      'macOS skin preview follows color selection and Auto at width $width',
      (tester) async {
        tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        final controller = _PreviewController();
        await _pumpSettings(tester, controller, appearance: true);
        tester.view.physicalSize = Size(width, 900);
        await tester.pumpAndSettle();

        String effectiveScheme() => tester
            .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview))
            .theme['ui']['effectiveColorScheme'] as String;
        Future<void> select(UiColorSchemeDto scheme) async {
          final option = find.descendant(
            of: find.byType(BigTextRadioGroup<UiColorSchemeDto>),
            matching: find.byKey(ValueKey(scheme)),
          );
          await tester.ensureVisible(option);
          await tester.tap(option);
          await tester.pumpAndSettle();
        }

        expect(find.byType(CandidatePanelPreview), findsOneWidget);
        expect(effectiveScheme(), 'light');
        final light = _panelColor(tester);
        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();
        expect(effectiveScheme(), 'dark');
        final dark = _panelColor(tester);
        expect(dark, isNot(light));

        // The selected appearance must reach the preview before saving finishes.
        controller.saveGate = Completer<bool>();
        await select(UiColorSchemeDto.light);
        expect(controller.uiSettings!.colorScheme, UiColorSchemeDto.auto);
        expect(effectiveScheme(), 'light');
        expect(_panelColor(tester), light);
        controller.saveGate!.complete(true);
        await tester.pumpAndSettle();
        controller.saveGate = null;
        expect(controller.uiSettings!.colorScheme, UiColorSchemeDto.light);

        tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
        await tester.pumpAndSettle();
        expect(_panelColor(tester), light);
        await select(UiColorSchemeDto.dark);
        expect(controller.uiSettings!.colorScheme, UiColorSchemeDto.dark);
        expect(effectiveScheme(), 'dark');
        expect(_panelColor(tester), dark);

        await select(UiColorSchemeDto.auto);
        expect(controller.uiSettings!.colorScheme, UiColorSchemeDto.auto);
        expect(effectiveScheme(), 'light');
        expect(_panelColor(tester), light);
        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();
        expect(effectiveScheme(), 'dark');
        expect(_panelColor(tester), dark);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  }

  testWidgets(
    'macOS skin preview follows a font drag before saving and changes direction',
    (tester) async {
      final controller = _PreviewController()
        ..updateSettings(
          fontSize: 24,
          orientation: PanelOrientationDto.vertical,
        );
      await _pumpSettings(tester, controller, appearance: true);
      expect(tester.widget<Flex>(_candidates).direction, Axis.vertical);
      expect(tester.widget<Text>(_firstText).style!.fontSize, 24);
      final originalHeight = tester.getSize(_panel).height;

      final fontRow = find.widgetWithText(
        SliderSetting,
        AppStrings.candidateFontSize,
      );
      await tester.ensureVisible(fontRow);
      await tester.pumpAndSettle();
      final slider = find.descendant(
        of: fontRow,
        matching: find.byType(FSlider),
      );
      final thumb = find.descendant(
        of: slider,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.onHorizontalDragUpdate != null,
        ),
      );
      await tester.ensureVisible(thumb);
      await tester.pumpAndSettle();
      final rect = tester.getRect(slider);
      final gesture = await tester.startGesture(tester.getCenter(thumb));
      // The first move starts the drag; the next move changes its value.
      await gesture.moveBy(const Offset(-24, 0));
      await tester.pump();
      await gesture.moveTo(Offset(rect.left + rect.width * .3, rect.center.dy));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveTo(Offset(rect.left + rect.width * .1, rect.center.dy));
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.widget<Text>(_firstText).style!.fontSize, 24);
      await tester.pump(const Duration(milliseconds: 80));
      final previewFont = tester.widget<Text>(_firstText).style!.fontSize!;
      expect(previewFont, lessThan(24));
      expect(tester.getSize(_panel).height, lessThan(originalHeight));
      expect(controller.savedFonts, isEmpty);
      await gesture.moveTo(Offset(rect.left + rect.width * .9, rect.center.dy));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(controller.savedFonts.single, greaterThan(24));
      expect(
        tester.widget<Text>(_firstText).style!.fontSize,
        controller.savedFonts.single,
      );

      controller.saveGate = Completer<bool>();
      final horizontal = find.text('横排');
      await tester.ensureVisible(horizontal);
      await tester.tap(horizontal);
      await tester.pump();
      expect(tester.widget<Flex>(_candidates).direction, Axis.horizontal);
      expect(controller.uiSettings!.orientation, PanelOrientationDto.vertical);
      controller.saveGate!.complete(true);
      await tester.pumpAndSettle();
      expect(
        controller.uiSettings!.orientation,
        PanelOrientationDto.horizontal,
      );
      expect(tester.widget<Flex>(_candidates).direction, Axis.horizontal);
      expect(
        tester.widget<Text>(_firstText).style!.fontSize,
        controller.savedFonts.single,
      );
      expect(tester.getSize(_panel).width, lessThanOrEqualTo(368));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('accent selection updates the preview before saving finishes', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final controller = _PreviewController()..saveGate = Completer<bool>();
      await _pumpSettings(tester, controller, appearance: true);
      final green = find.bySemanticsLabel(AppStrings.useColor('#0F9F8F'));
      await tester.ensureVisible(green);
      await tester.tap(green);
      await tester.pump();
      expect(
        tester
            .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview))
            .theme['ui']['accentColor'],
        {'red': 15, 'green': 159, 'blue': 143, 'alpha': 255},
      );
      expect(controller.uiSettings!.accentColor, '#3B73D9');
      controller.saveGate!.complete(true);
      await tester.pumpAndSettle();
      expect(controller.uiSettings!.accentColor, '#0F9F8F');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      semantics.dispose();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'editing target controls preview colors independently of appearance',
    (tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final controller = _PreviewController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: controller.info.platform,
          home: FScaffold(child: ThemeEditorSection(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      final light = _panelColor(tester);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      expect(_panelColor(tester), light);
      final editTarget = find.descendant(
        of: find.bySemanticsLabel('编辑目标'),
        matching: find.byWidgetPredicate((widget) => widget is FSelect<String>),
      );
      await tester.tap(editTarget);
      await tester.pumpAndSettle();
      await tester.tap(find.text('深色').last);
      await tester.pumpAndSettle();
      final dark = _panelColor(tester);
      expect(dark, isNot(light));
      controller.updateSettings(colorScheme: UiColorSchemeDto.light);
      await tester.pumpAndSettle();
      expect(_panelColor(tester), dark);
      await tester.tap(editTarget);
      await tester.pumpAndSettle();
      await tester.tap(find.text('浅色').last);
      await tester.pumpAndSettle();
      expect(_panelColor(tester), light);

      final radius = find.descendant(
        of: find.byKey(
          const ValueKey(('theme-control', 'common.cornerRadius')),
        ),
        matching: find.byType(FSlider),
      );
      await tester.ensureVisible(radius);
      final bounds = tester.getRect(radius);
      final drag = await tester.startGesture(
        Offset(bounds.left + bounds.width * 16 / 28, bounds.center.dy),
      );
      await drag.moveBy(const Offset(20, 0));
      await drag.moveTo(Offset(bounds.right - 1, bounds.center.dy));
      await tester.pump(const Duration(milliseconds: 80));
      Map<String, dynamic> preview() => tester
          .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview))
          .theme;
      expect(preview()['panel']['cornerRadius'], 28);
      expect(controller.uiSettings!.cornerRadius, isNull);
      controller.saveGate = Completer<bool>();
      await drag.up();
      await tester.pump();
      expect(preview()['panel']['cornerRadius'], 28);
      expect(controller.uiSettings!.cornerRadius, isNull);
      controller.saveGate!.complete(true);
      await tester.pumpAndSettle();
      controller.saveGate = null;
      expect(controller.uiSettings!.cornerRadius, 28);
      expect(tester.takeException(), isNull, reason: 'Slider commit');

      final backgroundColor = find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == '选择应用背景色',
      );
      await tester.ensureVisible(backgroundColor);
      await tester.tap(backgroundColor);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('theme-color-popup')),
          matching: find.byType(EditableText),
        ),
        '#102030',
      );
      await tester.pump(const Duration(milliseconds: 80));
      expect(_panelColor(tester), isNot(light));
      expect(controller.uiSettings!.backgroundColor, isEmpty);
      await tester.tap(find.text(AppStrings.cancel));
      await tester.pumpAndSettle();
      expect(_panelColor(tester), light);
      expect(tester.takeException(), isNull, reason: 'Color cancel');

      controller.saveGate = Completer<bool>();
      final resetRadius = find.bySemanticsLabel('圆角：恢复默认');
      await tester.ensureVisible(resetRadius);
      await tester.tap(resetRadius);
      await tester.pump();
      expect(preview()['panel']['cornerRadius'], 16);
      expect(controller.uiSettings!.cornerRadius, 28);
      controller.saveGate!.complete(true);
      await tester.pumpAndSettle();
      expect(controller.uiSettings!.cornerRadius, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  for (final entry in {
    BridgePlatform.macOs: TargetPlatform.macOS,
    BridgePlatform.android: TargetPlatform.android,
  }.entries) {
    testWidgets('${entry.key.name} appearance edits update the live preview', (
      tester,
    ) async {
      final controller = _PreviewController(entry.key);
      await _pumpSettings(tester, controller, appearance: true);
      final panel = entry.key == BridgePlatform.android
          ? find.byKey(const ValueKey('mobile-keyboard-preview'))
          : _panel;
      BoxDecoration decoration(Finder finder) =>
          tester.widget<Container>(finder).decoration! as BoxDecoration;
      final originalColor = decoration(panel).color;
      final radiusReset = find.bySemanticsLabel('圆角：恢复默认');
      expect(radiusReset, findsNothing);
      final radius = tester.widget<SliderSetting>(
        find.widgetWithText(SliderSetting, '圆角'),
      );
      final previewElement = tester.element(find.byType(CandidatePanelPreview));
      radius.onPreview!(24);
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        tester.element(find.byType(CandidatePanelPreview)),
        same(previewElement),
      );
      if (!controller.isMobile) {
        expect(decoration(panel).borderRadius, BorderRadius.circular(24));
      }
      final preview = tester.widget<CandidatePanelPreview>(
        find.byType(CandidatePanelPreview),
      );
      expect(preview.theme['candidate']['cornerRadius'], 16.5);
      if (controller.isMobile) {
        expect(
          decoration(find.byKey(const ValueKey('keyboard-preview-key-q')))
              .borderRadius,
          BorderRadius.circular(15),
        );
      }
      radius.onPreview!(0);
      await tester.pump(const Duration(milliseconds: 80));
      if (!controller.isMobile) {
        expect(decoration(panel).borderRadius, BorderRadius.zero);
      }
      controller.saveGate = Completer<bool>();
      radius.onChanged!(0);
      await tester.pump();
      expect(controller.uiSettings!.cornerRadius, isNull);
      controller.saveGate!.complete(true);
      await tester.pumpAndSettle();
      expect(controller.uiSettings!.cornerRadius, 0);

      final picker = find.byType(BackgroundPicker);
      final custom = find.descendant(
        of: picker,
        matching: find.byIcon(AppIcons.colorPicker),
      );
      Future<void> editBackground() async {
        await tester.ensureVisible(custom);
        await tester.tap(custom);
        await tester.pumpAndSettle();
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('theme-color-popup')),
            matching: find.byType(EditableText),
          ),
          '#102030',
        );
        await tester.pump(const Duration(milliseconds: 80));
      }

      await editBackground();
      expect(decoration(panel).color, isNot(originalColor));
      expect(decoration(panel).color!.a, originalColor!.a);
      expect(controller.uiSettings!.backgroundColor, isEmpty);
      if (controller.isMobile) {
        final resolved = tester
            .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview))
            .theme['mobile']['keyboard']['key']['background'];
        expect(
          decoration(find.byKey(const ValueKey('keyboard-preview-key-q')))
              .color,
          Color.fromARGB(
            resolved['alpha'] as int,
            resolved['red'] as int,
            resolved['green'] as int,
            resolved['blue'] as int,
          ),
        );
      }
      await tester.tap(find.text(AppStrings.cancel));
      await tester.pumpAndSettle();
      expect(decoration(panel).color, originalColor);

      await editBackground();
      controller.saveGate = Completer<bool>();
      await tester.tap(find.text(AppStrings.apply));
      await tester.pump(const Duration(milliseconds: 250));
      expect(controller.uiSettings!.backgroundColor, isEmpty);
      expect(decoration(panel).color, isNot(originalColor));
      controller.saveGate!.complete(true);
      await tester.pumpAndSettle();
      expect(controller.uiSettings!.backgroundColor, '#102030');
      if (!controller.isMobile) {
        expect(decoration(panel).borderRadius, BorderRadius.zero);
      }

      final reset = find.descendant(
        of: picker,
        matching: find.byIcon(AppIcons.arrowBackUp),
      );
      await tester.ensureVisible(reset);
      await tester.tap(reset);
      await tester.pumpAndSettle();
      expect(controller.uiSettings!.backgroundColor, isEmpty);
      expect(decoration(panel).color, originalColor);
      await tester.ensureVisible(radiusReset);
      await tester.tap(radiusReset);
      await tester.pumpAndSettle();
      expect(controller.uiSettings!.cornerRadius, isNull);
      expect(radiusReset, findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(entry.value));
  }

  testWidgets('automatic width fits vertical paging and visible preedit', (
    tester,
  ) async {
    _narrowScreen(tester);
    final controller = ViewController(BridgePlatform.macOs);
    addTearDown(controller.dispose);
    final theme = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 20,
      systemDark: false,
    );
    final panel = theme['panel'] as Map<String, dynamic>;
    panel['paddingLeft'] = 11;
    panel['paddingRight'] = 13;
    (theme['navigation'] as Map<String, dynamic>)['buttonSize'] = 100;
    (theme['font'] as Map<String, dynamic>)['preeditSize'] = 152;

    Future<void> pumpPreview({
      required bool showPreedit,
      int candidateCount = 1,
    }) async {
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: Align(
              alignment: Alignment.topLeft,
              child: CandidatePanelPreview(
                theme: theme,
                orientation: PanelOrientationDto.vertical,
                candidateCount: candidateCount,
                candidates: const [(text: 'a', comment: '')],
                showPreedit: showPreedit,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pumpPreview(showPreedit: false);
    expect(tester.getSize(_panel).width, closeTo(100 + 24, 0.01));

    await pumpPreview(showPreedit: true);
    final preeditWidth = tester.getSize(find.text('f')).width;
    expect(preeditWidth, greaterThan(100));
    final headerGap = (panel['gap'] as num).toDouble();
    expect(
      tester.getSize(_panel).width,
      closeTo(preeditWidth + headerGap + 100 + 24, 0.01),
    );

    await pumpPreview(showPreedit: false, candidateCount: 6);
    expect(_pcText('›'), findsNothing);
    expect(tester.getSize(_panel).width, lessThan(100 + 24));
    expect(
      tester.getSize(_panel).width,
      closeTo(tester.getSize(_candidates).width + 24, 0.01),
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final sample in [
    (
      name: 'dark-vertical-15',
      dark: true,
      vertical: true,
      font: 15.0,
      custom: false,
    ),
    (
      name: 'light-horizontal-20',
      dark: false,
      vertical: false,
      font: 20.0,
      custom: false,
    ),
    (
      name: 'dark-vertical-24',
      dark: true,
      vertical: true,
      font: 24.0,
      custom: false,
    ),
    (
      name: 'custom narrow candidates and inverted panel bounds',
      dark: false,
      vertical: true,
      font: 36.0,
      custom: true,
    ),
  ]) {
    testWidgets('${sample.name} fits a 400px viewport', (tester) async {
      _narrowScreen(tester);
      final controller = ViewController(BridgePlatform.macOs);
      addTearDown(controller.dispose);
      final theme = controller.resolveCandidatePanelPreview(
        colorScheme: sample.dark
            ? UiColorSchemeDto.dark
            : UiColorSchemeDto.light,
        accentColor: '#3B73D9',
        fontSize: sample.font,
        systemDark: sample.dark,
      );
      if (sample.custom) {
        final candidate = theme['candidate'] as Map<String, dynamic>;
        candidate['maxWidth'] = 72;
        candidate['paddingX'] = 50.4;
        final panel = theme['panel'] as Map<String, dynamic>;
        panel['minWidth'] = 480;
        panel['maxWidth'] = 160;
      }
      if (screenshotFontAvailable) {
        (theme['font'] as Map<String, dynamic>)['family'] =
            'CandidatePreviewScreenshot';
      }
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: FScaffold(
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: CandidatePanelPreview(
                  theme: theme,
                  orientation: sample.vertical
                      ? PanelOrientationDto.vertical
                      : PanelOrientationDto.horizontal,
                  showPreedit: true,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(_firstText).style!.fontSize, sample.font);
      expect(
        tester.widget<Flex>(_candidates).direction,
        sample.vertical ? Axis.vertical : Axis.horizontal,
      );
      final rect = tester.getRect(_panel);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(400));
      expect(tester.takeException(), isNull);
      if (sample.custom) {
        expect(rect.width, greaterThan(320));
      } else {
        await _capture(tester, sample.name);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets(
    'app theme and candidate panel preview include system color emoji font fallback on all platforms',
    (tester) async {
      for (final (platform, emojiFont) in [
        (BridgePlatform.windows, 'Segoe UI Emoji'),
        (BridgePlatform.macOs, 'Apple Color Emoji'),
        (BridgePlatform.ios, 'Apple Color Emoji'),
        (BridgePlatform.linux, 'Noto Color Emoji'),
        (BridgePlatform.android, 'Noto Color Emoji'),
      ]) {
        final controller = ViewController(platform);
        addTearDown(controller.dispose);
        final theme = controller.resolveCandidatePanelPreview(
          colorScheme: UiColorSchemeDto.light,
          accentColor: '#3B73D9',
          fontSize: 20,
          systemDark: false,
        );
        late BuildContext capturedContext;
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: platform,
            home: Builder(
              builder: (context) {
                capturedContext = context;
                return FScaffold(
                  child: CandidatePanelPreview(
                    theme: theme,
                    showPreedit: true,
                    candidates: const [
                      (text: '鸡🐔🐓1️⃣♥︎', comment: '🚫'),
                      (text: '键道', comment: 'jd'),
                    ],
                  ),
                );
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          Theme.of(capturedContext).textTheme.bodyMedium?.fontFamilyFallback,
          contains(emojiFont),
        );
        expect(
          capturedContext.theme.typography.body.md.fontFamilyFallback,
          contains(emojiFont),
        );
        final text = tester.widget<Text>(_firstText);
        expect(text.style?.fontFamilyFallback, contains(emojiFont));
        if (platform == BridgePlatform.windows) {
          expect(text.style?.fontFamilyFallback?.first, emojiFont);
          final span = text.textSpan as TextSpan;
          expect(
            span.children!.cast<TextSpan>().map(
              (run) => (run.text, run.style?.fontFamily),
            ),
            [
              ('鸡', null),
              ('🐔', emojiFont),
              ('🐓', emojiFont),
              ('1️⃣', emojiFont),
              ('♥︎', null),
            ],
          );
        }
      }
    },
  );

  testWidgets('candidate panel preview renders scheme-specific preedit', (
    tester,
  ) async {
    final controller = ViewController(BridgePlatform.macOs);
    addTearDown(controller.dispose);
    final theme = controller.resolveCandidatePanelPreview(
      colorScheme: UiColorSchemeDto.light,
      accentColor: '#3B73D9',
      fontSize: 20,
      systemDark: false,
    );
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: FScaffold(
          child: CandidatePanelPreview(
            theme: theme,
            showPreedit: true,
            preedit: '2',
            candidates: const [
              (text: '啊', comment: 'a'),
              (text: '爱', comment: 'ai'),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(_pcText('2'), findsWidgets);
    expect(_pcText('啊'), findsOneWidget);
  });
}
