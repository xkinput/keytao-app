import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/color_picker.dart';
import 'package:keytao/src/ui/features/skin/reset_slider.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/skin_previews.dart';
import 'package:keytao/src/ui/features/skin/system_font_picker.dart';
import 'package:keytao/src/ui/features/skin/theme_cards.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart';

final _page = GlobalKey();

Future<SkinController> _open(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  required Size size,
  double textScale = 1,
  void Function(SkinController app)? setUp,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final core = SkinCore();
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);
  final app = SkinController(platform, core)..activePage = AppPage.skin;
  addTearDown(app.dispose);
  setUp?.call(app);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: platform,
      home: RepaintBoundary(
        key: _page,
        child: AppShell(controller: app),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return app;
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  if (finder.hitTestable().evaluate().isEmpty) {
    await tester.ensureVisible(finder.last);
    await tester.pumpAndSettle();
  }
  await tester.tap(finder.hitTestable().last);
  await tester.pumpAndSettle();
}

void main() {
  for (final (platform, size) in const [
    (BridgePlatform.macOs, Size(1440, 1600)),
    (BridgePlatform.windows, Size(700, 1600)),
    (BridgePlatform.ios, Size(390, 1980)),
  ]) {
    testWidgets('applying a theme changes no colour and no size of the App '
        'at ${size.width}', (tester) async {
      final app = await _open(tester, platform: platform, size: size);
      Iterable<Rect> rects(Finder finder) => [
        for (final element in finder.evaluate())
          tester.getRect(find.byElementPredicate((e) => e == element)),
      ];
      // What shows the input theme.
      Iterable<Rect> places() => [
        for (final type in const [
          PreviewStage,
          ThemeCard,
          ThemeColorSwatch,
          ThemeFontWeightSelect,
        ])
          ...rects(find.byType(type)),
        // The accent reset and radius that the theme has.
        ...rects(byLabel('主题色：恢复默认')),
        ...rects(find.widgetWithText(ResetSlider, '圆角')),
      ];
      Iterable<Rect> names() => rects(find.text(app.core.theme.name));
      Future<ByteData> shoot() async => (await tester.runAsync(() async {
        final boundary =
            _page.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage();
        final bytes = await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        image.dispose();
        return bytes;
      }))!;

      // Lets the logo load.
      await shoot();
      await tester.pumpAndSettle();
      final before = places(), first = await shoot();
      final masks = [...before, ...names()];
      final cards = tester.widgetList<ThemeCard>(find.byType(ThemeCard));
      final other = cards.firstWhere(
        (card) =>
            !card.theme.current &&
            app.core
                    .resolve(
                      app.core.find(card.theme.id).source,
                      false,
                    )['ui']['accentColor']
                    .toString() !=
                app.core
                    .resolve(app.core.theme.source, false)['ui']['accentColor']
                    .toString(),
      );
      await _tap(tester, byLabel('应用主题 ${other.theme.name}'));
      // The pointer may still be over the card, and a message may show.
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(app.core.current, other.theme.id);
      expect(app.uiSettings!.accentColor, isNot('#3B73D9'));
      final radius =
          app.core.resolve(
                app.core.theme.source,
                false,
              )['panel']['cornerRadius']
              as num;
      expect(
        tester
            .widget<AppSlider>(find.widgetWithText(AppSlider, '圆角').first)
            .value,
        radius.round(),
      );

      expect(places(), before);
      final second = await shoot();
      masks.addAll(names());
      final width = size.width.toInt();
      final changed = <Offset>[];
      for (var i = 0; i < first.lengthInBytes; i += 4) {
        if (first.getUint32(i) == second.getUint32(i)) continue;
        final at = Offset((i ~/ 4 % width) + .5, (i ~/ 4 ~/ width) + .5);
        // A swatch has a ring around it.
        if (!masks.any((rect) => rect.inflate(4).contains(at))) {
          changed.add(at);
        }
      }
      expect(changed, isEmpty);
    });
  }

  for (final width in [320.0, 1200.0]) {
    testWidgets('nothing moves while a theme is being applied at $width', (
      tester,
    ) async {
      final app = await _open(
        tester,
        platform: width < 600 ? BridgePlatform.ios : BridgePlatform.macOs,
        size: Size(width, 1600),
        textScale: 1.5,
      );
      List<Rect> places() => [
        for (final button in [find.byType(AppButton), find.byType(ThemeCard)])
          for (final element in button.evaluate())
            tester.getRect(find.byElementPredicate((e) => e == element)),
      ];
      final before = places();
      expect(find.widgetWithText(AppButton, '编辑主题'), findsOneWidget);
      app.core.hold = Completer();
      final other = tester
          .widgetList<ThemeCard>(find.byType(ThemeCard))
          .firstWhere((card) => !card.theme.current);
      await tester.tap(byLabel('应用主题 ${other.theme.name}'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(app.savingTheme, isTrue);
      expect(places(), before);
      app.core.hold!.complete();
      await tester.pumpAndSettle();
      expect(app.core.current, other.theme.id);
      expect(places(), before);
    });
  }

  testWidgets('resetting 主题色 removes only the accent override', (tester) async {
    final app = await _open(
      tester,
      size: const Size(1200, 1600),
      setUp: (app) {
        app.core.adjustments['keytao.blank'] = const ThemeAdjustmentsDto(
          fontSize: 22,
          cornerRadius: 20,
          backgroundColor: '#EDF1F6',
          orientation: 'vertical',
        );
        app.selectTheme('keytao.blank');
        final current = app.uiSettings!;
        app.uiSettings = app.core.settings = ImeUiSettingsDto(
          colorScheme: UiColorSchemeDto.dark,
          effectiveColorScheme: EffectiveColorSchemeDto.dark,
          orientation: PanelOrientationDto.vertical,
          embeddedComposition: false,
          hideCandidatePanel: false,
          showTrayModeIndicator: current.showTrayModeIndicator,
          effectiveEmbeddedComposition: false,
          accentColor: current.accentColor,
          accentColorOverride: null,
          fontSize: 22,
          cornerRadius: 20,
          backgroundColor: '#EDF1F6',
          candidatePanelMaxWidth: 720,
          themeExists: current.themeExists,
          themePath: current.themePath,
          message: current.message,
        );
      },
    );
    expect(
      tester
          .widget<Pressable>(byLabel('主题色：恢复默认'))
          .onPress,
      isNull,
    );
    await _tap(tester, byLabel('草绿 #16A34A'));
    expect(app.themeAdjustments.accentColor, '#16A34A');
    expect(
      tester
          .widget<Pressable>(byLabel('主题色：恢复默认'))
          .onPress,
      isNotNull,
    );
    app.core.calls.clear();
    await _tap(tester, byLabel('主题色：恢复默认'));
    expect(app.core.calls, ['adjust accentColor null']);
    final after = app.uiSettings!;
    expect(app.themeAdjustments.accentColor, isNull);
    expect(after.accentColorOverride, isNull);
    expect(after.colorScheme, UiColorSchemeDto.dark);
    expect(after.orientation, PanelOrientationDto.vertical);
    expect(after.embeddedComposition, isFalse);
    expect(after.hideCandidatePanel, isFalse);
    expect(after.fontSize, 22);
    expect(after.cornerRadius, 20);
    expect(after.backgroundColor, '#EDF1F6');
    expect(after.candidatePanelMaxWidth, 720);
  });

  testWidgets('a new font writes only fontFamily and leaves the theme weights intact', (
    tester,
  ) async {
    final app = await _open(
      tester,
      size: const Size(1200, 1600),
      setUp: (app) {
        app.core
          ..current = app.core.fork(app.core.theme).id
          ..put('common.font.weight', 'regular', look: 'light')
          ..put('common.font.weight', 'bold', look: 'dark');
      },
    );
    await _tap(tester, find.text('字体'));
    await _tap(tester, find.text('Kaiti SC'));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(app.core.calls, ['adjust fontFamily "Kaiti SC"']);
    expect(app.themeAdjustments.fontFamily, 'Kaiti SC');
    expect(app.themeAdjustments.fontWeight, isNull);
  });

  for (final (platform, size) in const [
    (BridgePlatform.windows, Size(1200, 1600)),
    (BridgePlatform.ios, Size(390, 1980)),
  ]) {
    testWidgets('字重 row sits below 字体, writes via setThemeAdjustment, updates previews, and resets on $platform', (
      tester,
    ) async {
      final app = await _open(tester, platform: platform, size: size);
      final fontRect = tester.getRect(find.text('字体'));
      final weightLabel = find.text('字重');
      expect(weightLabel, findsOneWidget);
      final weightRect = tester.getRect(weightLabel);
      expect(weightRect.top, greaterThan(fontRect.top));

      AppSelect<String> select() => tester.widget<AppSelect<String>>(
        find.byWidgetPredicate(
          (widget) => widget is AppSelect<String> && widget.label == '字重',
        ),
      );
      expect(select().value, 'regular');
      expect(select().options.keys, themeFontWeights.keys);
      expect(tester.widget<Pressable>(byLabel('字重：恢复默认')).onPress, isNull);

      await _tap(tester, byLabel('字重：常规'));
      await _tap(tester, find.text('粗').last);
      expect(app.core.calls, ['adjust fontWeight "bold"']);
      expect(select().value, 'bold');
      expect(tester.widget<Pressable>(byLabel('字重：恢复默认')).onPress, isNotNull);
      for (final preview in tester.widgetList<CandidatePanelPreview>(
        find.descendant(
          of: find.byType(PreviewStage),
          matching: find.byType(CandidatePanelPreview),
        ),
      )) {
        expect(preview.theme['font']['weight'], 'bold');
        expect(preview.theme['mobile']['keyboard']['key']['fontWeight'], 'bold');
      }

      app.core.calls.clear();
      await _tap(tester, byLabel('字重：恢复默认'));
      expect(app.core.calls, ['adjust fontWeight null']);
      expect(select().value, 'regular');
      expect(tester.widget<Pressable>(byLabel('字重：恢复默认')).onPress, isNull);
      for (final preview in tester.widgetList<CandidatePanelPreview>(
        find.descendant(
          of: find.byType(PreviewStage),
          matching: find.byType(CandidatePanelPreview),
        ),
      )) {
        expect(preview.theme['font']['weight'], 'regular');
        expect(
          preview.theme['mobile']['keyboard']['key']['fontWeight'],
          'regular',
        );
      }

      // Choosing a font with limited weights narrows the offered weight options.
      await _tap(tester, find.text('字体'));
      await _tap(tester, find.text('Kaiti SC'));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(select().options.keys, ['regular', 'bold']);
    });
  }

  testWidgets(
    'adjustment record drives reset arrows and marked colour: weight-only edit keeps accent, background and radius unmarked and un-resettable',
    (tester) async {
      await _open(
        tester,
        size: const Size(1200, 1600),
        setUp: (app) {
          final current = app.uiSettings!;
          app.uiSettings = ImeUiSettingsDto(
            colorScheme: current.colorScheme,
            effectiveColorScheme: current.effectiveColorScheme,
            orientation: current.orientation,
            embeddedComposition: current.embeddedComposition,
            hideCandidatePanel: current.hideCandidatePanel,
            showTrayModeIndicator: current.showTrayModeIndicator,
            effectiveEmbeddedComposition: current.effectiveEmbeddedComposition,
            accentColor: '#1C1C1A',
            accentColorOverride: null,
            fontSize: current.fontSize,
            cornerRadius: 12,
            backgroundColor: '#F5F5F2',
            candidatePanelMaxWidth: current.candidatePanelMaxWidth,
            themeExists: current.themeExists,
            themePath: current.themePath,
            message: current.message,
          );
          app.core.settings = app.uiSettings;
        },
      );

      await _tap(tester, byLabel('字重：常规'));
      await _tap(tester, find.text('粗').last);

      // Only font weight changed -> only 字重 reset is active; 主题色, 背景色, 圆角 reset arrows stay disabled.
      expect(tester.widget<Pressable>(byLabel('字重：恢复默认')).onPress, isNotNull);
      expect(tester.widget<Pressable>(byLabel('主题色：恢复默认')).onPress, isNull);
      expect(tester.widget<Pressable>(byLabel('背景色：恢复默认')).onPress, isNull);
      expect(tester.widget<Pressable>(byLabel('圆角：恢复默认')).onPress, isNull);
      // Neither a preset swatch nor the custom colour dot is marked as chosen.
      expect(
        tester.widget<Pressable>(byLabel(AppStrings.chooseAccentColor)).selected,
        isFalse,
      );
      expect(
        tester.widget<Pressable>(byLabel('选择背景色')).selected,
        isFalse,
      );
    },
  );

  testWidgets('a thumb follows the finger and the previews every 80 ms', (
    tester,
  ) async {
    final app = await _open(tester, size: const Size(1440, 1200));
    double shown() => tester
        .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview).first)
        .theme['panel']['cornerRadius'];
    Slider thumb() => tester.widget(
      find.descendant(of: sliderOf('圆角'), matching: find.byType(Slider)),
    );
    final box = tester.getRect(find.byWidget(thumb()));
    Offset at(double value) =>
        Offset(box.left + box.width * value / 28, box.center.dy);
    final start = shown();
    final drag = await tester.startGesture(at(thumb().value));
    await drag.moveTo(at(20));
    await tester.pump();
    await drag.moveTo(at(24));
    await tester.pump();
    expect(thumb().value, closeTo(24, 1));
    expect(shown(), start);
    await tester.pump(const Duration(milliseconds: 80));
    expect(shown(), thumb().value);
    expect(app.uiSettings!.cornerRadius, isNull);
    await drag.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a value that cannot be saved is taken back', (tester) async {
    final app = await _open(tester, size: const Size(1440, 1200));
    app.core.failing = 'adjust';
    double shown() => tester
        .widget<CandidatePanelPreview>(find.byType(CandidatePanelPreview).first)
        .theme['panel']['cornerRadius'];
    final start = shown(), value = valueOf(tester, '圆角');
    final thumb = find.descendant(
      of: sliderOf('圆角'),
      matching: find.byType(Slider),
    );
    final drag = await tester.startGesture(tester.getCenter(thumb));
    await drag.moveBy(const Offset(60, 0));
    await tester.pump(const Duration(milliseconds: 80));
    expect(shown(), isNot(start));
    await drag.up();
    await tester.pumpAndSettle();
    expect(app.core.calls.single, startsWith('adjust cornerRadius '));
    expect(shown(), start);
    expect(valueOf(tester, '圆角'), value);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('a theme that is too long for text is offered as a file', (
    tester,
  ) async {
    final app = await _open(tester, size: const Size(1000, 900));
    app.core.longShare = true;
    for (final (answer, files) in [(AppStrings.cancel, 0), ('导出文件', 1)]) {
      await _tap(tester, byLabel('主题库操作'));
      await _tap(tester, find.text('复制分享串'));
      expect(find.text('分享串超过 4000 字符'), findsOneWidget);
      await _tap(tester, find.widgetWithText(AppButton, answer));
      expect(app.shared, hasLength(files));
    }
  });

  testWidgets('both previews of a wide window change to the other look', (
    tester,
  ) async {
    await _open(tester, size: const Size(1440, 900));
    List<Object?> looks() => [
      for (final preview in tester.widgetList<CandidatePanelPreview>(
        find.descendant(
          of: find.byType(PreviewStage),
          matching: find.byType(CandidatePanelPreview),
        ),
      ))
        preview.theme['ui']['effectiveColorScheme'],
    ];
    expect(looks(), ['light', 'light']);
    await _tap(tester, byLabel('预览深色'));
    expect(looks(), ['dark', 'dark']);
    await _tap(tester, byLabel('预览浅色'));
    expect(looks(), ['light', 'light']);
    // The tooltip.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('openSkin goes to a part of the page', (tester) async {
    final app = await _open(tester, size: const Size(1000, 900));
    app.selectPage(AppPage.about);
    await tester.pumpAndSettle();
    expect(find.byType(SkinCandidates), findsNothing);
    openSkin(app, SkinTab.candidate);
    await tester.pumpAndSettle();
    expect(app.activePage, AppPage.skin);
    expect(sliderOf(AppStrings.candidateFontSize), findsOneWidget);
  });

  for (final (width, scale) in [
    for (final width in [320.0, 390.0, 700.0, 840.0, 900.0, 1000.0, 1440.0])
      for (final scale in [1.0, 1.5]) (width, scale),
  ]) {
    testWidgets('every part fits $width wide with text of $scale', (
      tester,
    ) async {
      final phone = width < 600;
      await _open(
        tester,
        platform: phone ? BridgePlatform.android : BridgePlatform.windows,
        size: Size(width, 900),
        textScale: scale,
      );
      expect(tester.takeException(), isNull);
      for (final tab in SkinTab.values) {
        if (tab == (phone ? SkinTab.candidate : SkinTab.feedback)) continue;
        await _tap(tester, find.text(tab.label));
        expect(tester.takeException(), isNull, reason: tab.label);
        expect(cutSegments(tester), isEmpty, reason: tab.label);
        if (scale == 1) {
          expect(smallestSegments(tester), greaterThan(.9), reason: tab.label);
        }
      }
      await _tap(tester, find.text(SkinTab.theme.label));
      // Both library groups appear on one page without tabs.
      expect(find.byKey(const ValueKey('theme-groups')), findsNothing);
      expect(find.text('纯色'), findsOneWidget);
      expect(find.text('定制'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tap(tester, byLabel('主题库操作'));
      expect(find.text('粘贴导入'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tapAt(const Offset(2, 2));
      await tester.pumpAndSettle();
      await _tap(tester, byLabel(AppStrings.chooseAccentColor));
      expect(find.byKey(const ValueKey('theme-color-popup')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _tap(tester, find.text(AppStrings.cancel));
      await _tap(tester, find.text('字体'));
      expect(find.text('选择字体'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
