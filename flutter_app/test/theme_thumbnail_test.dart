import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/features/skin/theme_actions.dart';
import 'package:keytao/src/ui/features/skin/theme_cards.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart';

Future<SkinController> _openSkin(
  WidgetTester tester, {
  required BridgePlatform platform,
  Size size = const Size(1200, 900),
  double textScale = 1.0,
  void Function(SkinController app)? setUp,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  final core = SkinCore();
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);
  final app = SkinController(platform, core)..activePage = AppPage.skin;
  addTearDown(app.dispose);
  setUp?.call(app);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: platform,
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          textScaler: TextScaler.linear(textScale),
        ),
        child: AppShell(controller: app),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return app;
}

class _FailingExportCore extends SkinCore {
  Completer<void>? exportGate;
  bool failExport = false;

  @override
  Future<ThemeExportDto> crateApiCoreExportTheme({required String id}) async {
    if (exportGate != null) await exportGate!.future;
    if (failExport) throw StateError('export failed');
    return super.crateApiCoreExportTheme(id: id);
  }
}

void main() {
  testWidgets(
    'mobile and desktop controllers render the same combined day/night picture',
    (tester) async {
      final core = SkinCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final summary = (await core.crateApiCoreGetThemeLibrary()).first;

      for (final platform in const [
        BridgePlatform.macOs,
        BridgePlatform.windows,
        BridgePlatform.linux,
        BridgePlatform.android,
        BridgePlatform.ios,
      ]) {
        final app = SkinController(platform, core);
        addTearDown(app.dispose);
        await tester.pumpWidget(
          KeyTaoTheme(
            key: ValueKey(platform),
            platform: platform,
            home: Center(
              child: SizedBox(
                width: 180,
                child: ThemeThumbnail(controller: app, theme: summary),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final thumb = find.byType(ThemeThumbnail);
        final rect = tester.getRect(thumb);
        expect(rect.width, closeTo(180, 0.5));
        expect(rect.height, closeTo(148, 0.5));

        final panels = tester
            .widgetList<CandidatePanelPreview>(
              find.descendant(
                of: thumb,
                matching: find.byType(CandidatePanelPreview),
              ),
            )
            .toList();
        expect(panels, hasLength(2), reason: '${platform.name} candidate halves');
        expect(panels[0].theme['ui']['effectiveColorScheme'], 'light');
        expect(panels[1].theme['ui']['effectiveColorScheme'], 'dark');
        for (final panel in panels) {
          expect(panel.keyboard, isFalse);
          expect(panel.showPreedit, isFalse);
          expect(panel.showNavigation, isFalse);
          expect(panel.candidateCount, 3);
          expect(panel.candidates.map((c) => c.text).toList(), [
            '进',
            '今天',
            '近',
          ]);
        }

        final keyboards = tester
            .widgetList<MobileKeyboardPreview>(
              find.descendant(
                of: thumb,
                matching: find.byType(MobileKeyboardPreview),
              ),
            )
            .toList();
        expect(keyboards, hasLength(2), reason: '${platform.name} keyboard halves');
        expect(keyboards[0].theme['ui']['effectiveColorScheme'], 'light');
        expect(keyboards[1].theme['ui']['effectiveColorScheme'], 'dark');
        for (final kb in keyboards) {
          expect(kb.showToolbar, isFalse);
          expect(kb.showCandidates, isFalse);
          expect(kb.fullHeight, isTrue);
        }
      }
    },
  );

  testWidgets('the candidates sit close above the keyboard, the second one is chosen', (
    tester,
  ) async {
    final core = SkinCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final app = SkinController(BridgePlatform.macOs, core);
    addTearDown(app.dispose);
    final summary = (await core.crateApiCoreGetThemeLibrary()).first;

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: Center(
          child: SizedBox(
            width: 180,
            child: ThemeThumbnail(controller: app, theme: summary),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final thumb = find.byType(ThemeThumbnail);
    final thumbRect = tester.getRect(thumb);
    final upper = tester.getRect(
      find.descendant(
        of: thumb,
        matching: find.byKey(const ValueKey('theme-thumb-upper-light')),
      ),
    );
    final lower = tester.getRect(
      find.descendant(
        of: thumb,
        matching: find.byKey(const ValueKey('theme-thumb-lower-light')),
      ),
    );
    expect(upper.height, closeTo(48, 0.5));
    expect(lower.height, closeTo(100, 0.5));
    expect(upper.top, closeTo(thumbRect.top, 0.5));
    expect(lower.bottom, closeTo(thumbRect.bottom, 0.5));
    expect(upper.bottom, closeTo(lower.top, 0.5));

    // The second candidate ("今天", index 1) is the chosen one.
    final lightPanel = find.byType(CandidatePanelPreview).first;
    final item0 = tester.widget<Container>(
      find.descendant(
        of: lightPanel,
        matching: find.byKey(const ValueKey('candidate-preview-item-0')),
      ),
    );
    final item1 = tester.widget<Container>(
      find.descendant(
        of: lightPanel,
        matching: find.byKey(const ValueKey('candidate-preview-item-1')),
      ),
    );
    final item2 = tester.widget<Container>(
      find.descendant(
        of: lightPanel,
        matching: find.byKey(const ValueKey('candidate-preview-item-2')),
      ),
    );
    final deco0 = item0.decoration! as BoxDecoration;
    final deco1 = item1.decoration! as BoxDecoration;
    final deco2 = item2.decoration! as BoxDecoration;
    expect(deco1.color != deco0.color || deco1.gradient != null, isTrue);
    expect(deco0.color, equals(deco2.color));
  });

  testWidgets('diagonal cut separates day and night at 0%, 50%, 100% height', (
    tester,
  ) async {
    final core = SkinCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final app = SkinController(BridgePlatform.macOs, core);
    addTearDown(app.dispose);
    final summary = (await core.crateApiCoreGetThemeLibrary()).first;

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: Center(
          child: SizedBox(
            width: 180,
            child: ThemeThumbnail(controller: app, theme: summary),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final clipFinder = find.byKey(const ValueKey('theme-thumb-night-clip'));
    expect(clipFinder, findsOneWidget);
    final clipWidget = tester.widget<ClipPath>(clipFinder);
    final size = tester.getSize(clipFinder);
    final path = clipWidget.clipper!.getClip(size);

    for (final (yFrac, xCutFrac) in const [
      (0.0, 0.64),
      (0.5, 0.50),
      (1.0, 0.36),
    ]) {
      final y = (size.height * yFrac).clamp(0.5, size.height - 0.5);
      final xCut = size.width * xCutFrac;
      expect(
        path.contains(Offset(xCut - 2, y)),
        isFalse,
        reason: 'day side at y=$yFrac should be outside night clip',
      );
      expect(
        path.contains(Offset(xCut + 2, y)),
        isTrue,
        reason: 'night side at y=$yFrac should be inside night clip',
      );
    }
  });

  testWidgets('vertical theme keeps vertical orientation inside upper half', (
    tester,
  ) async {
    final core = SkinCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final app = SkinController(BridgePlatform.macOs, core);
    addTearDown(app.dispose);
    final copy = core.fork(core.find('keytao.blank'), name: '竖排主题');
    ((copy.source['pc'] as Map)['panel'] as Map)['orientation'] = 'vertical';
    for (final look in const ['light', 'dark']) {
      ((copy.looks[look] as Map)['panel'] as Map)['orientation'] = 'vertical';
    }
    final summary = (await core.crateApiCoreGetThemeLibrary()).firstWhere(
      (t) => t.id == copy.id,
    );

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: Center(
          child: SizedBox(
            width: 180,
            child: ThemeThumbnail(controller: app, theme: summary),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final thumb = find.byType(ThemeThumbnail);
    final upper = tester.getRect(
      find.descendant(
        of: thumb,
        matching: find.byKey(const ValueKey('theme-thumb-upper-light')),
      ),
    );
    final panels = tester
        .widgetList<CandidatePanelPreview>(
          find.descendant(
            of: thumb,
            matching: find.byType(CandidatePanelPreview),
          ),
        )
        .toList();
    expect(panels, hasLength(2));
    for (final panel in panels) {
      expect(panel.orientation, isNull);
      expect(panel.theme['panel']['orientation'], 'vertical');
    }

    final flex = tester.widget<Flex>(
      find
          .descendant(
            of: find.byType(CandidatePanelPreview).first,
            matching: find.byKey(const ValueKey('candidate-preview-candidates')),
          ),
    );
    expect(flex.direction, Axis.vertical);

    final panelRect = tester.getRect(find.byType(CandidatePanelPreview).first);
    expect(panelRect.top, greaterThanOrEqualTo(upper.top + 5.5));
    expect(panelRect.bottom, lessThanOrEqualTo(upper.bottom - 5.5));
    expect(panelRect.left, greaterThanOrEqualTo(upper.left + 11.5));
    expect(panelRect.right, lessThanOrEqualTo(upper.right - 11.5));
  });

  testWidgets(
    'null looks keep the same size and geometry while loading or on failure',
    (tester) async {
      final core = _FailingExportCore()..failExport = true;
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final app = SkinController(BridgePlatform.macOs, core);
      addTearDown(app.dispose);
      final summary = (await core.crateApiCoreGetThemeLibrary()).first;

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: Center(
            child: SizedBox(
              width: 180,
              child: ThemeThumbnail(controller: app, theme: summary),
            ),
          ),
        ),
      );
      final beforeSize = tester.getSize(find.byType(ThemeThumbnail));
      expect(beforeSize.width, closeTo(180, 0.5));
      expect(beforeSize.height, closeTo(148, 0.5));
      expect(
        find.byKey(const ValueKey('theme-thumb-candidate-summary')),
        findsNWidgets(2),
      );
      expect(
        find.byKey(const ValueKey('theme-thumb-keyboard-summary')),
        findsNWidgets(2),
      );

      await tester.pumpAndSettle();
      final afterSize = tester.getSize(find.byType(ThemeThumbnail));
      expect(afterSize, beforeSize);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (platform, size, scale) in const [
    (BridgePlatform.macOs, Size(1200, 900), 1.0),
    (BridgePlatform.macOs, Size(1200, 900), 1.5),
    (BridgePlatform.ios, Size(390, 844), 1.0),
    (BridgePlatform.ios, Size(390, 844), 1.5),
  ]) {
    testWidgets(
      'menu button does not overlap picture and card height matches '
      '(${platform.name} scale=$scale)',
      (tester) async {
        await _openSkin(
          tester,
          platform: platform,
          size: size,
          textScale: scale,
        );
        final card = find.byType(ThemeCard).first;
        expect(card, findsOneWidget);
        final thumb = find.descendant(
          of: card,
          matching: find.byType(ThemeThumbnail),
        );
        final menu = find.descendant(
          of: card,
          matching: find.byType(AppMenuButton),
        );
        final thumbRect = tester.getRect(thumb);
        final menuRect = tester.getRect(menu);
        expect(
          menuRect.top,
          greaterThanOrEqualTo(thumbRect.bottom),
          reason: '${platform.name} scale=$scale menu must not overlap picture',
        );

        final cardRect = tester.getRect(card);
        final context = tester.element(card);
        expect(
          cardRect.height,
          closeTo(ThemeCard.heightOf(context, cardRect.width), 0.5),
          reason: '${platform.name} scale=$scale ThemeCard.heightOf must match',
        );
      },
    );
  }

  testWidgets('skeleton has the same height as ThemeCard', (tester) async {
    final core = SkinCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final app = SkinController(BridgePlatform.macOs, core);
    addTearDown(app.dispose);
    final summary = (await core.crateApiCoreGetThemeLibrary()).first;

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 180,
                child: ThemeCard(
                  controller: app,
                  theme: summary,
                  working: false,
                  menu: const [],
                  onApply: null,
                ),
              ),
              const SizedBox(width: 180, child: ThemeCardSkeleton()),
            ],
          ),
        ),
      ),
    );
    await tester.pump(Duration.zero);
    final cardH = tester.getSize(find.byType(ThemeCard)).height;
    final skelH = tester.getSize(find.byType(ThemeCardSkeleton)).height;
    expect(skelH, closeTo(cardH, 0.5));
  });

  testWidgets('overwrite dialog thumbnail is 144 x 160', (tester) async {
    final app = await _openSkin(tester, platform: BridgePlatform.macOs);
    final existing = (await app.core.crateApiCoreGetThemeLibrary()).first;
    final context = tester.element(find.byType(AppShell));
    unawaited(
      askThemeOverwrite(
        context,
        existing.name,
        controller: app,
        existing: existing,
      ),
    );
    await tester.pumpAndSettle();
    final dialogThumb = find.descendant(
      of: find.byType(DialogPane),
      matching: find.byType(ThemeThumbnail),
    );
    expect(dialogThumb, findsOneWidget);
    final size = tester.getSize(dialogThumb);
    expect(size.width, closeTo(144, 0.5));
    expect(size.height, closeTo(160, 0.5));
  });

  testWidgets(
    'page rebuilds do not rebuild MobileKeyboardPreview inside ThemeThumbnail',
    (tester) async {
      final core = SkinCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);
      final app = SkinController(BridgePlatform.macOs, core);
      addTearDown(app.dispose);
      final source = core.themes.first.source;
      final looks = (
        light: app.resolveThemeEditorPreview(source: source, dark: false),
        dark: app.resolveThemeEditorPreview(source: source, dark: true),
      );

      var kbBuilds = 0;
      final prev = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
        if (e.widget is MobileKeyboardPreview) kbBuilds++;
        prev?.call(e, builtOnce);
      };
      addTearDown(() => debugOnRebuildDirtyWidget = prev);

      final tick = ValueNotifier<int>(0);
      addTearDown(tick.dispose);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: ValueListenableBuilder<int>(
            valueListenable: tick,
            builder: (_, value, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('rebuild $value'),
                SizedBox(
                  width: 180,
                  child: ThemeThumbnail.resolved(controller: app, looks: looks),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(kbBuilds, 2);

      for (var i = 1; i <= 5; i++) {
        tick.value = i;
        await tester.pump();
      }
      expect(
        kbBuilds,
        2,
        reason: 'parent rebuilds must reuse cached keyboards',
      );
    },
  );

  testWidgets('ThemeStrip on phone is one horizontal row of 158px cards', (
    tester,
  ) async {
    final app = await _openSkin(
      tester,
      platform: BridgePlatform.ios,
      size: const Size(390, 844),
    );
    expect(app.isMobile, isTrue);
    // One row for 纯色 and one for 定制.
    expect(find.byType(ThemeStrip), findsNWidgets(2));
    final strip = find.byType(ThemeStrip).first;
    final cards = find.descendant(of: strip, matching: find.byType(ThemeCard));
    expect(cards, findsAtLeastNWidgets(2));
    final first = tester.getRect(cards.at(0));
    final second = tester.getRect(cards.at(1));
    expect(first.width, closeTo(158, 0.5));
    expect(second.width, closeTo(158, 0.5));
    expect(first.top, closeTo(second.top, 0.5));
    expect(second.left, greaterThan(first.right));
    expect(tester.getSize(strip).height, closeTo(first.height, 0.5));
  });

  testWidgets('ThemeGrid keeps 2..4 columns with card width >= 150', (
    tester,
  ) async {
    final core = SkinCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);
    final app = SkinController(BridgePlatform.macOs, core);
    addTearDown(app.dispose);
    final summary = (await core.crateApiCoreGetThemeLibrary()).first;

    for (final (gridWidth, expectedCols) in const [
      (340.0, 2),
      (500.0, 3),
      (700.0, 4),
      (1200.0, 4),
    ]) {
      await tester.pumpWidget(
        KeyTaoTheme(
          key: ValueKey(gridWidth),
          platform: BridgePlatform.macOs,
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: gridWidth,
              child: ThemeGrid(
                count: 4,
                whole: true,
                card: (_, i) => ThemeCard(
                  key: ValueKey('g-$i'),
                  controller: app,
                  theme: summary,
                  working: false,
                  menu: const [],
                  onApply: null,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final card0 = tester.getRect(find.byKey(const ValueKey('g-0')));
      expect(card0.width, greaterThanOrEqualTo(150));
      final sameRowCount = [
        for (var i = 0; i < 4; i++)
          if ((tester.getRect(find.byKey(ValueKey('g-$i'))).top - card0.top)
                  .abs() <
              1)
            i,
      ].length;
      expect(sameRowCount, expectedCols, reason: 'gridWidth=$gridWidth');
    }
  });
}
