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
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'skin_fixture.dart';

Future<SkinController> _openSkin(
  WidgetTester tester, {
  required BridgePlatform platform,
  Size size = const Size(1200, 900),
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
      home: AppShell(controller: app),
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
  for (final platform in const [
    BridgePlatform.macOs,
    BridgePlatform.windows,
    BridgePlatform.linux,
  ]) {
    testWidgets(
      '${platform.name} theme cards show horizontal CandidatePanelPreview and no keyboard picture',
      (tester) async {
        await _openSkin(tester, platform: platform);
        final card = find.byType(ThemeCard).first;
        expect(card, findsOneWidget);

        final previews = tester
            .widgetList<CandidatePanelPreview>(
              find.descendant(
                of: card,
                matching: find.byType(CandidatePanelPreview),
              ),
            )
            .toList();
        expect(previews, hasLength(2));
        for (final preview in previews) {
          expect(preview.keyboard, isFalse);
          expect(preview.orientation, PanelOrientationDto.horizontal);
          expect(preview.showPreedit, isFalse);
          expect(preview.candidateCount, 3);
        }
        expect(
          previews[0].theme['ui']['effectiveColorScheme'],
          'light',
        );
        expect(
          previews[1].theme['ui']['effectiveColorScheme'],
          'dark',
        );
        expect(
          find.descendant(
            of: card,
            matching: find.byKey(const ValueKey('theme-thumb-keyboard')),
          ),
          findsNothing,
        );
      },
    );
  }

  for (final (platform, size) in const [
    (BridgePlatform.android, Size(390, 844)),
    (BridgePlatform.ios, Size(390, 844)),
    (BridgePlatform.android, Size(1200, 900)),
    (BridgePlatform.ios, Size(1200, 900)),
  ]) {
    testWidgets(
      '${platform.name} at ${size.width.round()}px keeps keyboard thumbnail and no CandidatePanelPreview',
      (tester) async {
        await _openSkin(tester, platform: platform, size: size);
        final card = find.byType(ThemeCard).first;
        expect(card, findsOneWidget);

        expect(
          find.descendant(
            of: card,
            matching: find.byType(CandidatePanelPreview),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: card,
            matching: find.byKey(const ValueKey('theme-thumb-keyboard')),
          ),
          findsOneWidget,
        );
      },
    );
  }

  testWidgets('vertical theme stays horizontal in desktop thumbnail', (
    tester,
  ) async {
    late String verticalId;
    await _openSkin(
      tester,
      platform: BridgePlatform.macOs,
      setUp: (app) {
        final copy = app.core.fork(app.core.find('keytao.blank'), name: '竖排主题');
        verticalId = copy.id;
        ((copy.source['pc'] as Map)['panel'] as Map)['orientation'] =
            'vertical';
        for (final look in const ['light', 'dark']) {
          ((copy.looks[look] as Map)['panel'] as Map)['orientation'] =
              'vertical';
        }
      },
    );
    final showAll = find.textContaining(RegExp(r'^显示全部 \d+ 套$'));
    if (showAll.evaluate().isNotEmpty) {
      await tester.ensureVisible(showAll);
      await tester.pumpAndSettle();
      await tester.tap(showAll);
      await tester.pumpAndSettle();
    }

    final verticalCard = find.byKey(ValueKey('theme-$verticalId'));
    expect(verticalCard, findsOneWidget);
    final previews = tester
        .widgetList<CandidatePanelPreview>(
          find.descendant(
            of: verticalCard,
            matching: find.byType(CandidatePanelPreview),
          ),
        )
        .toList();
    expect(previews, hasLength(2));
    for (final preview in previews) {
      expect(preview.theme['panel']['orientation'], 'vertical');
      expect(preview.orientation, PanelOrientationDto.horizontal);
    }
  });

  testWidgets(
    'desktop thumbnail shows summary fallback while loading or on failure',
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
              width: 160,
              height: 104,
              child: ThemeThumbnail(controller: app, theme: summary),
            ),
          ),
        ),
      );
      // Before async export finishes: summary placeholder, no exception.
      expect(
        find.byKey(const ValueKey('theme-thumb-candidate-summary')),
        findsNWidgets(2),
      );
      await tester.pumpAndSettle();
      // Export failed: stays on summary fallback cleanly.
      expect(
        find.byKey(const ValueKey('theme-thumb-candidate-summary')),
        findsNWidgets(2),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('overwrite dialog uses desktop candidate box on desktop', (
    tester,
  ) async {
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
    expect(
      find.descendant(
        of: dialogThumb,
        matching: find.byType(CandidatePanelPreview),
      ),
      findsNWidgets(2),
    );
  });
}
