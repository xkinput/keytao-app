import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/features/market/market_mine_page.dart';
import 'package:keytao/src/ui/features/market/market_page.dart';
import 'package:keytao/src/ui/features/market/market_share_page.dart';
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/menus.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';

import 'market_fixture.dart';

Future<({MarketController app, MarketCore core})> _pumpShell(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size size = const Size(1200, 840),
  MarketCore? core,
  AppPage initialPage = AppPage.input,
  double textScale = 1.0,
  bool signedIn = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  if (textScale != 1.0) {
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  RustLib.dispose();
  final marketCore = core ?? MarketCore();
  if (signedIn) {
    marketCore.account = const AccountUserDto(
      id: 7,
      nickname: '键友',
      email: 'user@example.invalid',
    );
  }
  RustLib.initMock(api: marketCore);
  addTearDown(RustLib.dispose);

  final app = MarketController(platform, marketCore);
  if (signedIn) {
    app.accountUser = marketCore.account;
  }
  app.activePage = initialPage;
  addTearDown(app.dispose);

  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
  await tester.pumpWidget(
    KeyTaoTheme(
      key: UniqueKey(),
      platform: platform,
      glass: false,
      home: AppMenus(
        platform: platform,
        controller: app,
        child: AppShell(controller: app),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  return (app: app, core: marketCore);
}

void main() {
  group('Market navigation tab', () {
    for (final (label, platform, size, expectedOrder) in const [
      (
        'desktop sidebar',
        BridgePlatform.macOs,
        Size(1200, 840),
        [
          ('ime', '输入工作台'),
          ('skin', '皮肤与键盘'),
          ('market', '在线市场'),
          ('library', '词库与设置'),
          ('ai', 'AI 智能服务'),
          ('settings', '输入设置'),
          ('about', '关于 KeyTao'),
        ],
      ),
      (
        'medium rail',
        BridgePlatform.macOs,
        Size(700, 840),
        [
          ('ime', '输入'),
          ('skin', '皮肤'),
          ('market', '市场'),
          ('library', '词库'),
          ('ai', 'AI'),
          ('settings', '设置'),
          ('about', '关于'),
        ],
      ),
      (
        'phone bottom bar',
        BridgePlatform.ios,
        Size(390, 844),
        [
          ('ime', '输入'),
          ('skin', '皮肤'),
          ('market', '市场'),
          ('library', '词库'),
          ('ai', 'AI'),
          ('settings', '设置'),
        ],
      ),
    ]) {
      testWidgets('places market between skin and library on $label', (
        tester,
      ) async {
        final (:app, core: _) = await _pumpShell(
          tester,
          platform: platform,
          size: size,
        );
        expect(
          app.visiblePages.map((p) => p.id).toList(),
          expectedOrder.map((e) => e.$1).toList(),
        );

        final isBar = size.width < 600;
        var prev = -1.0;
        for (final (id, text) in expectedOrder) {
          final nav = find.byKey(ValueKey('nav-$id'));
          expect(nav.hitTestable(), findsOneWidget, reason: '$label nav-$id');
          expect(
            find.descendant(of: nav, matching: find.text(text)),
            findsOneWidget,
            reason: '$label label $text',
          );
          final center = tester.getCenter(nav);
          final axis = isBar ? center.dx : center.dy;
          expect(axis, greaterThan(prev), reason: '$label order $id');
          prev = axis;
        }

        final marketNav = find.byKey(const ValueKey('nav-market'));
        expect(
          find.descendant(
            of: marketNav,
            matching: find.byIcon(AppIcons.buildingStore),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets(
      'SkinPage has no market entry button on desktop, medium, or phone',
      (tester) async {
        for (final (platform, size) in const [
          (BridgePlatform.macOs, Size(1200, 840)),
          (BridgePlatform.macOs, Size(700, 840)),
          (BridgePlatform.ios, Size(390, 844)),
          (BridgePlatform.ios, Size(320, 780)),
        ]) {
          await _pumpShell(
            tester,
            platform: platform,
            size: size,
            initialPage: AppPage.skin,
          );
          expect(find.byKey(const ValueKey('market-entry-top')), findsNothing);
          expect(find.byKey(const ValueKey('market-entry-row')), findsNothing);
          expect(
            find.descendant(
              of: find.byType(SkinPage),
              matching: find.text('在线市场'),
            ),
            findsNothing,
          );
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'search index exposes 在线市场 as top-level page and selects the tab',
      (tester) async {
        final (:app, core: _) = await _pumpShell(
          tester,
          size: const Size(1200, 840),
          initialPage: AppPage.input,
        );
        final entries = buildSearchIndex(app);
        final matches = entries.where((e) => e.id == 'page:market').toList();
        expect(matches, hasLength(1));
        final entry = matches.single;
        expect(entry.name, '在线市场');
        expect(entry.path, isNull);
        expect(entry.icon, AppIcons.buildingStore);

        final ctx = tester.element(find.byType(AppShell));
        await entry.open(ctx, app);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(app.activePage.id, 'market');
        expect(find.byType(MarketPage), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.bySemanticsLabel('返回'),
          ),
          findsNothing,
        );
      },
    );

    testWidgets(
      'MarketPage has no back button; sub-pages (我的分享, 分享, detail) return to it',
      (tester) async {
        final (:app, core: _) = await _pumpShell(
          tester,
          platform: BridgePlatform.ios,
          size: const Size(390, 844),
          signedIn: true,
        );
        await tester.tap(find.byKey(const ValueKey('nav-market')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(app.activePage.id, 'market');
        expect(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.bySemanticsLabel('返回'),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.text('在线市场'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.text('我的分享'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.text('分享'),
          ),
          findsOneWidget,
        );

        // Open 我的分享 and return
        await tester.tap(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.text('我的分享'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(MarketMinePage), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('返回'));
        await tester.pumpAndSettle();
        expect(find.byType(MarketMinePage), findsNothing);
        expect(app.activePage.id, 'market');

        // Open 分享 and return
        await tester.tap(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.text('分享'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(MarketSharePage), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('返回'));
        await tester.pumpAndSettle();
        expect(find.byType(MarketSharePage), findsNothing);
        expect(app.activePage.id, 'market');

        // Open phone detail sub-page and return
        await tester.tap(find.byKey(const ValueKey('market-card-open-t-03')));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel('返回'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('返回'));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byType(MarketPage),
            matching: find.bySemanticsLabel('返回'),
          ),
          findsNothing,
        );
        expect(app.activePage.id, 'market');
      },
    );

    testWidgets(
      'keyboard shortcuts map 1..7 on desktop (3 = market) and 1..6 on mobile',
      (tester) async {
        final (:app, core: _) = await _pumpShell(
          tester,
          platform: BridgePlatform.windows,
          size: const Size(1200, 840),
        );
        Focus.of(tester.element(find.byType(AppShell))).requestFocus();
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        try {
          for (final (key, ch, expectedId) in const [
            (LogicalKeyboardKey.digit2, '2', 'skin'),
            (LogicalKeyboardKey.digit3, '3', 'market'),
            (LogicalKeyboardKey.digit4, '4', 'library'),
            (LogicalKeyboardKey.digit5, '5', 'ai'),
            (LogicalKeyboardKey.digit6, '6', 'settings'),
            (LogicalKeyboardKey.digit7, '7', 'about'),
            (LogicalKeyboardKey.digit1, '1', 'ime'),
          ]) {
            await tester.sendKeyEvent(key, character: ch);
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
            expect(app.activePage.id, expectedId, reason: 'Ctrl+$ch');
          }
        } finally {
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        }
      },
    );
  });

  group('Lazy load & state preservation', () {
    testWidgets(
      'does not load market at app start; loads on first open and preserves state across switches',
      (tester) async {
        final core = MarketCore();
        final (:app, core: _) = await _pumpShell(
          tester,
          size: const Size(1200, 840),
          core: core,
          signedIn: true,
        );

        // At App start on 输入工作台: zero market calls.
        expect(core.listCalls, isEmpty);
        expect(core.loadCalls, isEmpty);
        expect(core.marksCalls, 0);
        expect(core.mineCalls, 0);

        // Switching to 皮肤与键盘 still does not load the market.
        await tester.tap(find.byKey(const ValueKey('nav-skin')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(core.listCalls, isEmpty);
        expect(core.loadCalls, isEmpty);

        // Opening 在线市场 for the first time loads list + previews.
        await tester.tap(find.byKey(const ValueKey('nav-market')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(core.listCalls, hasLength(1));
        expect(core.loadCalls, isNotEmpty);

        final state = MarketState.of(app);

        // Change sort -> newest and scroll down on themes.
        await tester.tap(find.byKey(const ValueKey('market-sort-button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(find.text('最新').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        final marketScroll = tester
            .state<ScrollableState>(
              find
                  .descendant(
                    of: find.byType(MarketPage),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            )
            .position;
        expect(marketScroll.maxScrollExtent, greaterThan(140));
        marketScroll.jumpTo(140);
        await tester.pump();

        final listCallsBefore = core.listCalls.length;
        final loadCallsBefore = core.loadCalls.length;
        final cachedBefore = state.cachedPreviewCount;
        expect(cachedBefore, greaterThan(0));
        expect(state.sort, MarketSortDto.newest);
        expect(marketScroll.pixels, closeTo(140, 1));

        // Switch to 皮肤与键盘 and back to 在线市场.
        await tester.tap(find.byKey(const ValueKey('nav-skin')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(app.activePage, AppPage.skin);

        await tester.tap(find.byKey(const ValueKey('nav-market')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(app.activePage.id, 'market');

        expect(state.kind, MarketKindDto.theme);
        expect(state.sort, MarketSortDto.newest);
        expect(marketScroll.pixels, closeTo(140, 1));
        expect(state.cachedPreviewCount, cachedBefore);
        expect(core.listCalls.length, listCallsBefore);
        expect(core.loadCalls.length, loadCallsBefore);

        // Scroll back to top, switch kind=keyboard + query='键', then switch pages and back.
        marketScroll.jumpTo(0);
        await tester.pump();
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('market-kind-segmented')),
            matching: find.byKey(const ValueKey(MarketKindDto.keyboard)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('market-search-field')),
            matching: find.byType(EditableText),
          ),
          '键',
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 100));
        final listCalls2 = core.listCalls.length;

        await tester.tap(find.byKey(const ValueKey('nav-ime')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.tap(find.byKey(const ValueKey('nav-market')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(state.kind, MarketKindDto.keyboard);
        expect(state.sort, MarketSortDto.newest);
        expect(state.query, '键');
        expect(state.submittedQuery, '键');
        expect(core.listCalls.length, listCalls2);
      },
    );
  });

  group('Phone 6-item bottom bar measurements', () {
    const ids = ['ime', 'skin', 'market', 'library', 'ai', 'settings'];
    const labels = ['输入', '皮肤', '市场', '词库', 'AI', '设置'];

    for (final width in const [320.0, 360.0, 390.0]) {
      for (final scale in const [1.0, 2.0]) {
        testWidgets(
          '6 items fit cleanly at ${width.round()}px with ${(scale * 100).round()}% text',
          (tester) async {
            await _pumpShell(
              tester,
              platform: BridgePlatform.ios,
              size: Size(width, 780),
              textScale: scale,
            );

            // Select the market tab to check the active mark in a middle slot.
            await tester.tap(find.byKey(const ValueKey('nav-market')));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            expect(
              tester.takeException(),
              isNull,
              reason: 'overflow at ${width}px scale=$scale',
            );

            final markFinder = find.byKey(const ValueKey('nav-active-mark'));
            expect(markFinder, findsOneWidget);
            final markRect = tester.getRect(markFinder);

            for (var i = 0; i < ids.length; i++) {
              final nav = find.byKey(ValueKey('nav-${ids[i]}'));
              expect(nav.hitTestable(), findsOneWidget);
              final tabRect = tester.getRect(nav);
              expect(
                tabRect.width,
                greaterThanOrEqualTo(44.0),
                reason: '${ids[i]} width at ${width}px scale=$scale',
              );
              expect(
                tabRect.height,
                greaterThanOrEqualTo(44.0),
                reason: '${ids[i]} height at ${width}px scale=$scale',
              );

              final textFinder = find.descendant(
                of: nav,
                matching: find.text(labels[i]),
              );
              expect(textFinder, findsOneWidget);
              final paragraph =
                  tester.renderObject(textFinder) as RenderParagraph;
              expect(
                paragraph.didExceedMaxLines,
                isFalse,
                reason: '${labels[i]} truncated at ${width}px scale=$scale',
              );
              final textRect = tester.getRect(textFinder);
              final iconFinder = find.descendant(
                of: nav,
                matching: find.byType(Icon),
              );
              final iconRect = tester.getRect(iconFinder);

              expect(
                textRect.left,
                greaterThanOrEqualTo(tabRect.left),
                reason: '${labels[i]} left clipped at ${width}px scale=$scale',
              );
              expect(
                textRect.right,
                lessThanOrEqualTo(tabRect.right),
                reason: '${labels[i]} right clipped at ${width}px scale=$scale',
              );

              if (ids[i] == 'market') {
                // Selected mark holds both icon and label without cutting either.
                expect(
                  iconRect.top,
                  greaterThanOrEqualTo(markRect.top),
                  reason: 'icon top inside mark at ${width}px scale=$scale',
                );
                expect(
                  textRect.bottom,
                  lessThanOrEqualTo(markRect.bottom),
                  reason: 'label bottom inside mark at ${width}px scale=$scale',
                );
                expect(
                  textRect.left,
                  greaterThanOrEqualTo(markRect.left),
                  reason: 'label left inside mark at ${width}px scale=$scale',
                );
                expect(
                  textRect.right,
                  lessThanOrEqualTo(markRect.right),
                  reason: 'label right inside mark at ${width}px scale=$scale',
                );
              } else {
                // Selected mark must not touch any neighbour's icon or label.
                expect(
                  markRect.overlaps(iconRect),
                  isFalse,
                  reason:
                      'mark overlaps ${ids[i]} icon at ${width}px scale=$scale',
                );
                expect(
                  markRect.overlaps(textRect),
                  isFalse,
                  reason:
                      'mark overlaps ${ids[i]} label at ${width}px scale=$scale',
                );
                if (i == 1) {
                  // Left neighbour (skin) has positive gap to mark.
                  expect(
                    markRect.left - textRect.right,
                    greaterThan(0),
                    reason:
                        'mark touches left neighbour label at ${width}px scale=$scale',
                  );
                  expect(
                    markRect.left - iconRect.right,
                    greaterThan(0),
                    reason:
                        'mark touches left neighbour icon at ${width}px scale=$scale',
                  );
                } else if (i == 3) {
                  // Right neighbour (library) has positive gap to mark.
                  expect(
                    textRect.left - markRect.right,
                    greaterThan(0),
                    reason:
                        'mark touches right neighbour label at ${width}px scale=$scale',
                  );
                  expect(
                    iconRect.left - markRect.right,
                    greaterThan(0),
                    reason:
                        'mark touches right neighbour icon at ${width}px scale=$scale',
                  );
                }
              }
            }
          },
        );
      }
    }
  });
}
