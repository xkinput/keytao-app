import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_library_page.dart';
import 'package:keytao/src/ui/features/market/market_detail.dart';
import 'package:keytao/src/ui/features/market/market_page.dart';
import 'package:keytao/src/ui/features/market/market_share_support.dart'
    show classifyMarketError, formatMarketCount, notifyMarketCatalogChanged;
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart'
    show CandidatePanelPreview;
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart'
    show CoverResizeImage, resetThemeBackgroundImageCacheForTest;
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart' show RefreshIndicator;

import 'market_fixture.dart';

Future<({MarketController app, MarketCore core})> _pumpMarketApp(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size size = const Size(1200, 840),
  MarketCore? core,
  bool openMarketDirectly = false,
  bool disableAnimations = false,
  double textScale = 1.0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  if (disableAnimations) {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(reduceMotion: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
  }
  if (textScale != 1.0) {
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }

  RustLib.dispose();
  final marketCore = core ?? MarketCore();
  RustLib.initMock(api: marketCore);
  addTearDown(RustLib.dispose);

  final app = MarketController(platform, marketCore);
  app.selectPage(openMarketDirectly ? AppPage.market : AppPage.skin);
  addTearDown(app.dispose);

  await tester.pumpWidget(
    KeyTaoTheme(
      key: UniqueKey(),
      platform: platform,
      glass: false,
      home: AppShell(controller: app),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  return (app: app, core: marketCore);
}

void main() {
  group('Market entry & search index', () {
    testWidgets('search index contains 在线市场 as a top-level page', (
      tester,
    ) async {
      final (:app, :core) = await _pumpMarketApp(tester);
      final entries = buildSearchIndex(app);
      final marketEntry = entries.where((e) => e.id == 'page:market').firstOrNull;
      expect(marketEntry, isNotNull);
      expect(marketEntry!.name, '在线市场');
      expect(marketEntry.path, isNull);
    });
  });

  group('Market browse, search, paging, offline & refresh', () {
    testWidgets('responsive grid column counts match prototype breakpoints', (
      tester,
    ) async {
      for (final (width, expectedCols) in const [
        (390.0, 2),
        (768.0, 3),
        (1200.0, 4),
        (1400.0, 5),
      ]) {
        await _pumpMarketApp(
          tester,
          platform: width < 600 ? BridgePlatform.ios : BridgePlatform.macOs,
          size: Size(width, 840),
          openMarketDirectly: true,
        );
        await tester.pump(const Duration(milliseconds: 100));
        final first = tester.getRect(
          find.byKey(const ValueKey('market-card-t-01')),
        );
        final secondRow = tester.getRect(
          find.byKey(ValueKey('market-card-t-${(expectedCols + 1).toString().padLeft(2, '0')}')),
        );
        final lastOfFirstRow = tester.getRect(
          find.byKey(ValueKey('market-card-t-${expectedCols.toString().padLeft(2, '0')}')),
        );
        expect(lastOfFirstRow.top, closeTo(first.top, 1.0));
        expect(secondRow.top, greaterThan(first.bottom));
      }
    });

    testWidgets('search debounces 300 ms and older response never replaces newer one', (
      tester,
    ) async {
      final firstSearch = Completer<MarketListPageDto>();
      final secondSearch = Completer<MarketListPageDto>();
      final core = MarketCore();
      final originalList = core;
      core.onList = (kind, query, cursor) {
        if (query == '青') return firstSearch.future;
        if (query == '琥珀') return secondSearch.future;
        return Future.value(
          MarketListPageDto(
            items: [for (final s in originalList.themeSeeds.take(4)) s.item],
            nextCursor: null,
          ),
        );
      };

      await _pumpMarketApp(tester, core: core, openMarketDirectly: true);

      final searchField = find.byType(EditableText);
      await tester.enterText(searchField, '青');
      await tester.pump(const Duration(milliseconds: 200));
      expect(core.listCalls.where((c) => c.query == '青'), isEmpty);

      await tester.pump(const Duration(milliseconds: 150));
      expect(core.listCalls.where((c) => c.query == '青'), hasLength(1));

      await tester.enterText(searchField, '琥珀');
      await tester.pump(const Duration(milliseconds: 350));
      expect(core.listCalls.where((c) => c.query == '琥珀'), hasLength(1));

      // Newer response finishes FIRST.
      secondSearch.complete(
        MarketListPageDto(items: [core.themeSeeds[1].item], nextCursor: null),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('琥珀夜航'), findsOneWidget);

      // Older response arrives LATE — must NOT replace newer results!
      firstSearch.complete(
        MarketListPageDto(items: [core.themeSeeds[0].item], nextCursor: null),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('琥珀夜航'), findsOneWidget);
      expect(find.text('青瓷微雨'), findsNothing);
    });

    testWidgets('skeleton, empty, no-result, failed next page, and phone pull to refresh', (
      tester,
    ) async {
      // 1. Skeleton while loading
      final pending = Completer<MarketListPageDto>();
      final core = MarketCore()..onList = (_, _, _) => pending.future;
      await _pumpMarketApp(tester, core: core, openMarketDirectly: true);
      expect(find.byKey(const ValueKey('market-skeleton-0')), findsOneWidget);
      pending.complete(const MarketListPageDto(items: [], nextCursor: null));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 2. Empty state
      expect(find.text('还没有分享的主题'), findsOneWidget);
      expect(find.text('分享'), findsWidgets);

      // 3. No search result + clear search
      core.onList = null;
      await tester.enterText(find.byType(EditableText), '不存在的主题');
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('没有找到与「不存在的主题」相关的主题'), findsOneWidget);
      await tester.tap(find.text('清除搜索'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('青瓷微雨'), findsOneWidget);

      // 4. Failed next page keeps existing items and offers retry
      core.failNextPage = true;
      final marketScroll = find.descendant(
        of: find.byType(MarketPage),
        matching: find.byType(CustomScrollView),
      );
      await tester.drag(marketScroll, const Offset(0, -1600));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey('market-card-t-12')), findsOneWidget);
      expect(find.byKey(const ValueKey('market-load-more-retry')), findsOneWidget);

      core.failNextPage = false;
      await tester.tap(find.byKey(const ValueKey('market-load-more-retry')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.drag(marketScroll, const Offset(0, -600));
      await tester.pump();
      expect(find.text('朱砂印泥'), findsOneWidget);
    });

    testWidgets('pull to refresh on phone reloads list', (tester) async {
      final core = MarketCore();
      await _pumpMarketApp(
        tester,
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
        core: core,
        openMarketDirectly: true,
      );
      expect(find.byType(RefreshIndicator), findsOneWidget);
      final before = core.listCalls.length;
      final marketScroll = find.descendant(
        of: find.byType(MarketPage),
        matching: find.byType(CustomScrollView),
      );
      await tester.fling(marketScroll, const Offset(0, 400), 1000);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(core.listCalls.length, greaterThan(before));
    });

    testWidgets('offline shows retry banner and installed items stay usable', (
      tester,
    ) async {
      final core = MarketCore();
      core.seedInstalledTheme('t-01');
      final (:app, core: _) = await _pumpMarketApp(
        tester,
        core: core,
        openMarketDirectly: true,
      );

      // Go offline and refresh
      core.offline = true;
      await MarketState.of(app).refresh();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('当前离线，已下载的内容仍可使用'), findsOneWidget);
      // Installed item t-01 can still be used offline!
      final card1 = find.byKey(const ValueKey('market-card-t-01'));
      final useBtn = find.descendant(of: card1, matching: find.text('使用'));
      expect(useBtn, findsOneWidget);
      await tester.tap(useBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.descendant(of: card1, matching: find.text('使用中')), findsOneWidget);

      // Retry after coming back online clears offline banner
      core.offline = false;
      await tester.tap(find.text('重试').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('当前离线，已下载的内容仍可使用'), findsNothing);
    });
  });

  group('Market card previews, concurrency, download & use', () {
    testWidgets('lazy preview max 4 concurrent, no height jump, broken item isolated', (
      tester,
    ) async {
      final seeds = prototypeThemeSeeds();
      seeds[1] = MarketSeedItem(
        item: seeds[1].item,
        backingThemeId: seeds[1].backingThemeId,
        broken: true,
      );
      final pendingLoads = <String, Completer<MarketLoadedItemDto>>{};
      final core = MarketCore(themeSeeds: seeds);
      core.onLoad = (item) {
        if (item.id == 't-02') {
          return Future.error(
            const MarketErrorDto(
              code: MarketErrorCodeDto.invalid,
              message: '损坏的主题 JSON',
            ),
          );
        }
        final c = Completer<MarketLoadedItemDto>();
        pendingLoads[item.id] = c;
        return c.future;
      };

      await _pumpMarketApp(
        tester,
        size: const Size(1200, 840),
        core: core,
        openMarketDirectly: true,
      );

      // Record card height BEFORE preview arrives.
      final card1 = find.byKey(const ValueKey('market-card-t-01'));
      final heightBefore = tester.getRect(card1).height;

      // Concurrency cap strictly <= 4.
      expect(core.peakActiveLoads, lessThanOrEqualTo(4));
      expect(core.activeLoads, lessThanOrEqualTo(4));

      // Complete loaded previews cleanly and verify height before/after.
      final cleanCore = MarketCore(themeSeeds: seeds);
      while (pendingLoads.isNotEmpty) {
        final entries = pendingLoads.entries.toList();
        pendingLoads.clear();
        for (final entry in entries) {
          final seed = cleanCore.themeSeeds.firstWhere(
            (s) => s.item.id == entry.key,
            orElse: () => cleanCore.themeSeeds.first,
          );
          final loaded =
              await (cleanCore.noSuchMethod(
                    Invocation.method(#crateApiMarketMarketLoad, const [], {
                      #item: seed.item,
                    }),
                  )
                  as Future<MarketLoadedItemDto>);
          entry.value.complete(loaded);
        }
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 100));

      final heightAfter = tester.getRect(card1).height;
      expect(heightAfter, closeTo(heightBefore, 0.5));
      // Broken card t-02 renders plain fallback colors without crashing siblings
      expect(find.byKey(const ValueKey('market-card-t-02')), findsOneWidget);
      expect(find.byKey(const ValueKey('market-card-t-03')), findsOneWidget);
    });

    testWidgets('download -> progress -> use -> using, needs update, and retry on fail', (
      tester,
    ) async {
      final installGate = Completer<MarketInstallResultDto>();
      final core = MarketCore()..pageSize = 20;
      core.failingInstallId = 't-04';
      core.onInstall = (item) {
        if (item.id == 't-03') return installGate.future;
        return Future.error(
          const MarketErrorDto(
            code: MarketErrorCodeDto.unavailable,
            message: '下载失败',
          ),
        );
      };

      final (:app, core: _) = await _pumpMarketApp(
        tester,
        size: const Size(1200, 900),
        core: core,
        openMarketDirectly: true,
      );

      // t-17 has formatVersion 4 -> 需要更新 App and never loaded/downloaded
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -800));
      await tester.pump();
      final card17 = find.byKey(const ValueKey('market-card-t-17'));
      expect(
        find.descendant(of: card17, matching: find.text('需要更新 App')),
        findsOneWidget,
      );
      expect(core.loadCalls.contains('t-17'), isFalse);

      // Scroll back to top
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 800));
      await tester.pump();

      // Download t-03 -> shows progress bar -> completes to 使用 -> tap 使用 -> 使用中
      final card3 = find.byKey(const ValueKey('market-card-t-03'));
      await tester.tap(find.descendant(of: card3, matching: find.text('下载')));
      await tester.pump();
      expect(find.descendant(of: card3, matching: find.text('下载中')), findsOneWidget);

      final localCopy = core.fork(core.find('keytao.ridge'), name: '雾竹烟雨');
      core.installed['t-03'] = InstalledMarketItemDto(
        kind: MarketKindDto.theme,
        localId: localCopy.id,
        contentHash: core.themeSeeds[2].item.contentHash,
      );
      installGate.complete(
        MarketInstallResultDto(
          itemId: 't-03',
          kind: MarketKindDto.theme,
          localId: localCopy.id,
          localName: localCopy.name,
          disposition: 'imported',
          contentHash: core.themeSeeds[2].item.contentHash,
          warnings: const [],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.descendant(of: card3, matching: find.text('使用')), findsOneWidget);
      await tester.tap(find.descendant(of: card3, matching: find.text('使用')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.descendant(of: card3, matching: find.text('使用中')), findsOneWidget);
      expect(app.activeThemeId, localCopy.id);
      expect(core.calls, contains('apply ${localCopy.id}'));

      // Download failure on t-04 shows 下载失败 + 重试, and retry succeeds
      final card4 = find.byKey(const ValueKey('market-card-t-04'));
      await tester.tap(find.descendant(of: card4, matching: find.text('下载')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.descendant(of: card4, matching: find.text('下载失败')), findsOneWidget);
      expect(find.descendant(of: card4, matching: find.text('重试')), findsOneWidget);

      core.onInstall = null;
      core.failingInstallId = null;
      await tester.tap(find.descendant(of: card4, matching: find.text('重试')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.descendant(of: card4, matching: find.text('使用')), findsOneWidget);
    });

    testWidgets('keyboard use goes through controller.applyKeyboardProfile', (
      tester,
    ) async {
      final core = MarketCore();
      await _pumpMarketApp(
        tester,
        size: const Size(1200, 840),
        core: core,
        openMarketDirectly: true,
      );

      // Switch to 键盘 tab
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('market-kind-segmented')),
          matching: find.byKey(const ValueKey(MarketKindDto.keyboard)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final card1 = find.byKey(const ValueKey('market-card-k-01'));
      await tester.tap(find.descendant(of: card1, matching: find.text('下载')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.descendant(of: card1, matching: find.text('使用')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(core.appliedKeyboards, contains('custom.mkt.k-01'));
      expect(find.descendant(of: card1, matching: find.text('使用中')), findsOneWidget);
    });
  });

  group('Market detail, report, block author, local deletion & memory', () {
    testWidgets('desktop opens detail dialog; report & block hide author immediately', (
      tester,
    ) async {
      final core = MarketCore();
      await _pumpMarketApp(
        tester,
        size: const Size(1200, 840),
        core: core,
        openMarketDirectly: true,
      );

      // Tap card t-03 (author: 砚台, id: a-yan) -> opens DialogPane
      await tester.tap(find.byKey(const ValueKey('market-card-open-t-03')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text('桌面候选框'), findsOneWidget);
      expect(find.text('移动端键盘'), findsOneWidget);

      // Open more menu -> 举报
      await tester.tap(find.bySemanticsLabel('更多操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('举报'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('广告'));
      await tester.pump();
      await tester.enterText(find.byType(EditableText).last, '重复推广');
      await tester.pump();
      await tester.tap(find.text('提交举报'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(core.reports, hasLength(1));
      expect(core.reports.single.reason, MarketReportReasonDto.spam);
      expect(core.reports.single.detail, '重复推广');

      // Open more menu -> 屏蔽此作者 -> confirm -> hides author in list & search immediately
      expect(
        find.byKey(const ValueKey('market-blocked-authors-button')),
        findsNothing,
      );
      await tester.tap(find.bySemanticsLabel('更多操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('屏蔽此作者'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('屏蔽'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump(const Duration(milliseconds: 350));

      expect(core.blockedAuthors, contains('a-yan'));
      expect(find.text('雾竹烟雨'), findsNothing);
      // Toast carries 「撤销」 action; tapping it unblocks immediately.
      expect(find.text('已屏蔽作者「砚台」'), findsOneWidget);
      expect(find.text('撤销'), findsOneWidget);
      await tester.tap(find.text('撤销'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(core.blockedAuthors, isNot(contains('a-yan')));
      expect(find.text('雾竹烟雨'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('market-blocked-authors-button')),
        findsNothing,
      );
    });

    testWidgets(
      'blocked authors button appears below 加载更多 and opens unblock dialog',
      (tester) async {
        final core = MarketCore(pageSize: 3);
        final (:app, core: _) = await _pumpMarketApp(
          tester,
          size: const Size(1200, 1000),
          core: core,
          openMarketDirectly: true,
        );

        // Nothing is shown when nobody is blocked.
        final blockedBtn = find.byKey(
          const ValueKey('market-blocked-authors-button'),
        );
        expect(blockedBtn, findsNothing);

        // Block an author -> button appears below 加载更多.
        await MarketState.of(app).blockAuthor('a-yan', name: '砚台');
        await tester.pump();
        expect(blockedBtn, findsOneWidget);
        final loadMore = find.byKey(const ValueKey('market-load-more'));
        expect(loadMore, findsOneWidget);
        expect(
          tester.getRect(blockedBtn).top,
          greaterThan(tester.getRect(loadMore).bottom),
        );

        // Open dialog -> shows author name and 取消屏蔽.
        await tester.tap(blockedBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(DialogPane), findsOneWidget);
        expect(find.text('砚台'), findsOneWidget);
        final unblockBtn = find.byKey(const ValueKey('market-unblock-a-yan'));
        expect(unblockBtn, findsOneWidget);

        // Unblock last author -> closes dialog, hides button, restores item.
        await tester.tap(unblockBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(core.blockedAuthors, isEmpty);
        expect(find.byType(DialogPane), findsNothing);
        expect(blockedBtn, findsNothing);
      },
    );

    testWidgets('marketCatalogRevision reloads public list on next view', (
      tester,
    ) async {
      final core = MarketCore();
      final (:app, core: _) = await _pumpMarketApp(
        tester,
        size: const Size(1200, 840),
        core: core,
        openMarketDirectly: true,
      );
      final callsBefore = core.listCalls.length;
      notifyMarketCatalogChanged(app);
      // Opening market again triggers reload because catalog revision bumped.
      await MarketState.of(app).ensureLoaded();
      await tester.pump();
      expect(core.listCalls.length, greaterThan(callsBefore));
    });

    testWidgets('signed-out 分享 opens login dialog over MarketPage', (
      tester,
    ) async {
      final core = MarketCore();
      await _pumpMarketApp(
        tester,
        size: const Size(1200, 840),
        core: core,
        openMarketDirectly: true,
      );
      await tester.tap(
        find.descendant(
          of: find.byType(MarketPage),
          matching: find.text('分享'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(DialogPane), findsOneWidget);
    });

    testWidgets('share menu entries use AppIcons.buildingStore', (
      tester,
    ) async {
      final entries = keyboardMenu(
        free: true,
        builtIn: false,
        onDuplicate: () {},
        onRename: () {},
        onCopy: () {},
        onExport: () {},
        onDelete: () {},
        onShareToMarket: () {},
      ).expand((g) => g);
      final shareEntry = entries.firstWhere((e) => e.label == '分享到在线市场');
      expect(shareEntry.icon, AppIcons.buildingStore);
    });

    testWidgets('phone opens detail as sub-page', (tester) async {
      await _pumpMarketApp(
        tester,
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
        openMarketDirectly: true,
      );
      await tester.tap(find.byKey(const ValueKey('market-card-open-t-03')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DialogPane), findsNothing);
      expect(find.text('桌面候选框'), findsOneWidget);
      expect(find.bySemanticsLabel('返回'), findsOneWidget);
    });

    testWidgets('locally deleted item counts as not installed; withdrawn active item stays usable', (
      tester,
    ) async {
      final core = MarketCore();
      final installed1 = core.seedInstalledTheme('t-01');
      final installed2 = core.seedInstalledTheme('t-02', active: true);
      final (:app, core: _) = await _pumpMarketApp(
        tester,
        core: core,
        openMarketDirectly: true,
      );

      // Delete t-01 locally -> counts as not installed
      core.deleteLocalTheme(installed1.id);
      await MarketState.of(app).syncLocalState();
      await tester.pump();
      final card1 = find.byKey(const ValueKey('market-card-t-01'));
      expect(find.descendant(of: card1, matching: find.text('下载')), findsOneWidget);

      // Owner withdraws t-02 from server -> stays active & locally usable!
      core.withdrawFromServer('t-02');
      await MarketState.of(app).refresh();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(app.activeThemeId, installed2.id);
      expect(core.themes.any((t) => t.id == installed2.id), isTrue);
    });

    testWidgets(
      're-installing an already-present item returns alreadyInstalled without duplicating',
      (tester) async {
        final core = MarketCore();
        await _pumpMarketApp(
          tester,
          core: core,
          openMarketDirectly: true,
        );

        // Simulate core already having t-01 locally while UI state was stale.
        final existing = core.seedInstalledTheme('t-01');
        final countBefore = core.themes.length;
        final card1 = find.byKey(const ValueKey('market-card-t-01'));
        expect(
          find.descendant(of: card1, matching: find.text('下载')),
          findsOneWidget,
        );

        await tester.tap(
          find.descendant(of: card1, matching: find.text('下载')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(core.themes.length, countBefore);
        expect(
          find.descendant(of: card1, matching: find.text('使用')),
          findsOneWidget,
        );
        expect(find.text('已在本机「${existing.name}」'), findsOneWidget);
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets('scrolling through 200 items keeps bounded resolved preview cache', (
      tester,
    ) async {
      final base = prototypeThemeSeeds();
      final seeds200 = [
        for (var i = 0; i < 200; i++)
          MarketSeedItem(
            backingThemeId: base[i % base.length].backingThemeId,
            item: makeMarketTheme(
              id: 'bulk-$i',
              name: '主题 #$i',
              authorId: 'author-${i % 10}',
              authorName: '作者${i % 10}',
            ),
          ),
      ];
      final core = MarketCore(themeSeeds: seeds200, pageSize: 200);
      final (:app, core: _) = await _pumpMarketApp(
        tester,
        size: const Size(1200, 840),
        core: core,
        openMarketDirectly: true,
      );

      final scroll = find.byType(CustomScrollView);
      for (var step = 0; step < 30; step++) {
        await tester.drag(scroll, const Offset(0, -600));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 30));
      }

      final state = MarketState.of(app);
      expect(core.loadCalls.length, greaterThan(MarketState.maxCachedPreviews));
      expect(
        state.cachedPreviewCount,
        lessThanOrEqualTo(MarketState.maxCachedPreviews),
      );
      expect(state.cachedPreviewCount, lessThan(200));
    });

    testWidgets('renders cleanly at textScale 1.5 without overflow', (
      tester,
    ) async {
      await _pumpMarketApp(
        tester,
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
        openMarketDirectly: true,
        textScale: 1.5,
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      expect(
        find.descendant(
          of: find.byType(MarketPage),
          matching: find.text('在线市场'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('keyboard focus and screen reader semantics are exposed cleanly', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        await _pumpMarketApp(
          tester,
          size: const Size(1200, 840),
          openMarketDirectly: true,
        );
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.bySemanticsLabel('返回'), findsNothing);
        expect(find.bySemanticsLabel('我的分享'), findsOneWidget);
        expect(find.bySemanticsLabel('分享'), findsOneWidget);
        expect(find.bySemanticsLabel('浏览类型'), findsOneWidget);
        expect(find.bySemanticsLabel(RegExp('按名称搜索')), findsOneWidget);
        expect(find.bySemanticsLabel('青瓷微雨，作者 林间松'), findsOneWidget);

        // Tab key traverses interactive controls inside MarketPage.
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(FocusManager.instance.primaryFocus, isNotNull);
      } finally {
        semantics.dispose();
      }
    });
  });

  group('Final round-1 review regression tests', () {
    testWidgets(
      'Finding 1: 503, 404, 429, and unknown errors never show raw object names in list, detail, or report',
      (tester) async {
        final failures = <({String name, Object error, String expectContains})>[
          (
            name: '503',
            error: const MarketErrorDto(
              code: MarketErrorCodeDto.unavailable,
              message: '市场服务暂时不可用',
            ),
            expectContains: '市场服务暂时不可用',
          ),
          (
            name: '404',
            error: const MarketErrorDto(
              code: MarketErrorCodeDto.notFound,
              message: '该内容不存在或已下架',
            ),
            expectContains: '该内容不存在或已下架',
          ),
          (
            name: '429',
            error: const MarketErrorDto(
              code: MarketErrorCodeDto.rateLimited,
              message: '操作过于频繁',
              retryAfterSecs: 60,
            ),
            expectContains: '1 分钟',
          ),
          (
            name: 'unknown',
            error: _OpaqueFailure(),
            expectContains: '操作失败',
          ),
        ];

        for (final f in failures) {
          // 1) List browse error
          final listCore = MarketCore()..listError = f.error;
          await _pumpMarketApp(
            tester,
            core: listCore,
            openMarketDirectly: true,
          );
          expect(
            find.textContaining('Instance of'),
            findsNothing,
            reason: 'list ${f.name} must not show raw object name',
          );
          expect(
            find.textContaining(f.expectContains),
            findsOneWidget,
            reason: 'list ${f.name} should show Chinese text',
          );

          // 2) Detail download error + 3) Report error
          final detailCore = MarketCore()
            ..installError = f.error
            ..reportError = f.error;
          await _pumpMarketApp(
            tester,
            core: detailCore,
            openMarketDirectly: true,
          );
          await tester.tap(find.byKey(const ValueKey('market-card-open-t-01')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final dialog = find.byType(DialogPane);
          await tester.tap(
            find.descendant(of: dialog, matching: find.text('下载')),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            find.textContaining('Instance of'),
            findsNothing,
            reason: 'detail download ${f.name} must not show raw object name',
          );
          expect(
            find.textContaining(f.expectContains),
            findsWidgets,
            reason: 'detail download ${f.name} should show Chinese text',
          );
          await tester.pump(const Duration(seconds: 4));

          // Open report dialog from detail menu and submit.
          await tester.tap(
            find.descendant(
              of: dialog,
              matching: find.bySemanticsLabel('更多操作'),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 200));
          await tester.tap(find.text('举报'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.tap(find.text('提交举报'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          expect(
            find.textContaining('Instance of'),
            findsNothing,
            reason: 'report ${f.name} must not show raw object name',
          );
          expect(
            find.textContaining(f.expectContains),
            findsOneWidget,
            reason: 'report ${f.name} should show Chinese text',
          );
          await tester.pump(const Duration(milliseconds: 200));
        }
      },
    );

    testWidgets(
      'Round 2 Finding 1: non-Chinese error text always falls back to App Chinese sentences',
      (tester) async {
        // English MarketErrorDto messages must fall back to Chinese.
        final cases = <(Object, String)>[
          (
            const MarketErrorDto(
              code: MarketErrorCodeDto.unavailable,
              message: 'Service temporarily unavailable',
            ),
            '市场服务暂时不可用',
          ),
          (
            const MarketErrorDto(
              code: MarketErrorCodeDto.notFound,
              message: 'Item not found',
            ),
            '该内容不存在或已下架',
          ),
          (
            const MarketErrorDto(
              code: MarketErrorCodeDto.rateLimited,
              message: 'Too many requests',
              retryAfterSecs: 60,
            ),
            '操作过于频繁，请等待 1 分钟后重试',
          ),
          (
            const MarketErrorDto(
              code: MarketErrorCodeDto.invalid,
              message: 'No such file or directory (os error 2)',
            ),
            '内容无效',
          ),
          (
            PlatformException(
              code: 'socket',
              message: 'SocketException: Failed host lookup',
            ),
            '操作失败',
          ),
          (
            PlatformException(
              code: 'timeout',
              message: 'TimeoutException after 0:00:15.000000',
            ),
            '操作失败',
          ),
          (StateError('No element'), '操作失败'),
          (StateError('AnyhowException: database locked'), '操作失败'),
        ];
        for (final (err, expected) in cases) {
          final msg = classifyMarketError(err).message;
          expect(
            msg,
            contains(expected),
            reason: '$err must map to Chinese fallback, got "$msg"',
          );
          expect(
            RegExp(r'[\u4E00-\u9FFF]').hasMatch(msg),
            isTrue,
            reason: '$err message must contain Chinese: "$msg"',
          );
          expect(
            msg.contains('Service temporarily') ||
                msg.contains('Item not found') ||
                msg.contains('Too many') ||
                msg.contains('SocketException') ||
                msg.contains('TimeoutException') ||
                msg.contains('No element') ||
                msg.contains('AnyhowException') ||
                msg.contains('os error'),
            isFalse,
            reason: '$err leaked raw English text: "$msg"',
          );
        }

        // Chinese messages still pass through cleanly.
        expect(
          classifyMarketError(
            const MarketErrorDto(
              code: MarketErrorCodeDto.unavailable,
              message: '服务维护中',
            ),
          ).message,
          '服务维护中',
        );
        expect(classifyMarketError(StateError('切换键盘失败')).message, '切换键盘失败');
      },
    );

    testWidgets(
      'Round 2 Finding 2: download never waits on busy library; useItem returns immediately when busy and never applies later',
      (tester) async {
        final core = MarketCore();
        final (:app, core: _) = await _pumpMarketApp(
          tester,
          core: core,
          openMarketDirectly: true,
        );
        final state = MarketState.of(app);
        final item1 = core.themeSeeds[0].item;
        final item2 = core.themeSeeds[1].item;
        core.seedInstalledTheme(item2.id);
        await state.syncLocalState();
        await tester.pump();

        // Keep theme library busy indefinitely.
        final revBefore = app.themeLibraryRevision;
        app.savingTheme = true;
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        app.notifyListeners();
        await tester.pump();

        // 1) Download completes immediately without hanging on savingTheme.
        MarketInstallResultDto? downloadRes;
        var downloadDone = false;
        unawaited(
          state.download(item1).then((res) {
            downloadRes = res;
            downloadDone = true;
          }),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          downloadDone,
          isTrue,
          reason: 'download must complete immediately without waiting on savingTheme',
        );
        expect(downloadRes, isNotNull);
        expect(state.isDownloading(item1.id), isFalse);
        expect(state.isInstalled(item1), isTrue);
        expect(app.themeLibraryRevision, greaterThan(revBefore));

        // 2) Button for installed item2 is disabled while busy, and direct
        //    useItem returns false at once with no applyingId left behind.
        final card2 = find.byKey(const ValueKey('market-card-t-02'));
        final useBtn2 = tester.widget<AppButton>(
          find.descendant(
            of: card2,
            matching: find.widgetWithText(AppButton, '使用'),
          ),
        );
        expect(useBtn2.onPress, isNull);
        final activeBefore = app.activeThemeId;
        final ok = await state.useItem(item2);
        expect(ok, isFalse);
        expect(state.applyingId, isNull);

        // 3) Later when savingTheme clears, nothing applies behind user's back.
        app.savingTheme = false;
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        app.notifyListeners();
        await tester.pump(const Duration(milliseconds: 50));
        expect(app.activeThemeId, activeBefore);

        // Same for keyboards while controller.busy is true.
        final kbBusyGate = Completer<void>();
        unawaited(app.run(() => kbBusyGate.future));
        await tester.pump();
        final kbItem = core.keyboardSeeds.first.item;
        final kbRes = await state.download(kbItem);
        expect(kbRes, isNotNull);
        expect(state.isDownloading(kbItem.id), isFalse);
        expect(state.isInstalled(kbItem), isTrue);
        expect(app.keyboards.any((k) => k.id == kbRes!.localId), isTrue);

        final kbOk = await state.useItem(kbItem);
        expect(kbOk, isFalse);
        expect(state.applyingId, isNull);

        kbBusyGate.complete();
        await tester.pump(const Duration(milliseconds: 50));
        expect(core.appliedKeyboards, isEmpty);

        // Newest read wins on overlapping reloadKeyboardLibrary calls.
        final olderRead = Completer<List<KeyboardSummaryDto>>();
        final newerRead = Completer<List<KeyboardSummaryDto>>();
        var readSeq = 0;
        core.onGetKeyboardLibrary = () =>
            (++readSeq == 1 ? olderRead.future : newerRead.future);
        final first = app.reloadKeyboardLibrary();
        final second = app.reloadKeyboardLibrary();
        final newestList = [
          ...core.localKeyboards,
          const KeyboardSummaryDto(
            id: 'custom.newest',
            name: '最新键盘',
            description: '',
            builtIn: false,
            current: false,
            hasMnemonics: false,
            recommendedSchemas: [],
            previewLayoutJson: '{}',
          ),
        ];
        newerRead.complete(newestList);
        await second;
        olderRead.complete(const []);
        await first;
        expect(app.keyboards.any((k) => k.id == 'custom.newest'), isTrue);
        core.onGetKeyboardLibrary = null;
        await tester.pump(const Duration(milliseconds: 50));
      },
    );

    testWidgets(
      'Round 2 Finding 3: two concurrent theme and keyboard downloads both show 使用 and appear in library',
      (tester) async {
        final core = MarketCore();
        final (:app, core: _) = await _pumpMarketApp(
          tester,
          core: core,
          openMarketDirectly: true,
        );
        final state = MarketState.of(app);
        final t1 = core.themeSeeds[0].item;
        final t2 = core.themeSeeds[1].item;
        final revBefore = app.themeLibraryRevision;

        final gate1 = Completer<MarketInstallResultDto>();
        final gate2 = Completer<MarketInstallResultDto>();
        core.onInstall = (item) {
          if (item.id == t1.id) return gate1.future;
          if (item.id == t2.id) return gate2.future;
          return Future.error(StateError('unexpected'));
        };

        final f1 = state.download(t1);
        final f2 = state.download(t2);
        await tester.pump();

        // Complete both simultaneously while savingTheme was true, then clear.
        final r1 = core.seedInstalledTheme(t1.id);
        final r2 = core.seedInstalledTheme(t2.id);
        app.savingTheme = true;
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        app.notifyListeners();
        gate1.complete(
          MarketInstallResultDto(
            itemId: t1.id,
            kind: MarketKindDto.theme,
            localId: r1.id,
            localName: r1.name,
            disposition: 'imported',
            contentHash: t1.contentHash,
            warnings: const [],
          ),
        );
        gate2.complete(
          MarketInstallResultDto(
            itemId: t2.id,
            kind: MarketKindDto.theme,
            localId: r2.id,
            localName: r2.name,
            disposition: 'imported',
            contentHash: t2.contentHash,
            warnings: const [],
          ),
        );

        var bothDone = false;
        unawaited(
          Future.wait([f1, f2]).then((_) => bothDone = true),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          bothDone,
          isTrue,
          reason: 'concurrent theme downloads must both finish without waiting',
        );
        app.savingTheme = false;
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        app.notifyListeners();
        await tester.pump();

        expect(app.themeLibraryRevision, greaterThanOrEqualTo(revBefore + 2));
        expect(state.isInstalled(t1), isTrue);
        expect(state.isInstalled(t2), isTrue);
        expect(state.canUseItem(t1), isTrue);
        expect(state.canUseItem(t2), isTrue);

        // Both cards show enabled 使用 and pressing either succeeds immediately.
        final c1 = find.byKey(const ValueKey('market-card-t-01'));
        final c2 = find.byKey(const ValueKey('market-card-t-02'));
        expect(find.descendant(of: c1, matching: find.text('使用')), findsOneWidget);
        expect(find.descendant(of: c2, matching: find.text('使用')), findsOneWidget);
        expect(await state.useItem(t2), isTrue);
        expect(app.activeThemeId, r2.id);

        // Concurrent keyboard downloads: both appear in controller.keyboards and show 使用.
        core.onInstall = null;
        final k1 = core.keyboardSeeds[0].item;
        final k2 = core.keyboardSeeds[1].item;
        await Future.wait([state.download(k1), state.download(k2)]);
        await tester.pump();
        expect(state.isInstalled(k1), isTrue);
        expect(state.isInstalled(k2), isTrue);
        expect(app.keyboards.any((k) => k.id == 'custom.mkt.${k1.id}'), isTrue);
        expect(app.keyboards.any((k) => k.id == 'custom.mkt.${k2.id}'), isTrue);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 50));
      },
    );

    testWidgets(
      'Round 2 Finding 4: previews keyed by id+contentHash recover from broken, in-flight, and queued old hashes while keeping ready picture until new arrives',
      (tester) async {
        final core = MarketCore();
        RustLib.dispose();
        RustLib.initMock(api: core);
        addTearDown(RustLib.dispose);
        final app = MarketController(BridgePlatform.macOs, core);
        addTearDown(app.dispose);
        final state = MarketState.of(app);

        final v1 = makeMarketTheme(
          id: 't-hash',
          name: '变更测试',
          authorId: 'a-1',
          authorName: '作者',
          contentHash: marketHash('hash-v1'),
        );
        final v2 = makeMarketTheme(
          id: 't-hash',
          name: '变更测试',
          authorId: 'a-1',
          authorName: '作者',
          contentHash: marketHash('hash-v2'),
        );
        final v3 = makeMarketTheme(
          id: 't-hash',
          name: '变更测试',
          authorId: 'a-1',
          authorName: '作者',
          contentHash: marketHash('hash-v3'),
        );

        final readyLook = core.find('keytao.peach');
        MarketLoadedItemDto loadedFor(MarketItemDto item) => MarketLoadedItemDto(
          kind: MarketKindDto.theme,
          contentHash: item.contentHash,
          fromCache: false,
          lightPreviewJson: jsonEncode(readyLook.looks['light']),
          darkPreviewJson: jsonEncode(readyLook.looks['dark']),
        );

        // (a) Old hash v1 fails (broken) -> watching new hash v2 loads cleanly!
        core.onLoad = (item) async {
          if (item.contentHash == v1.contentHash) {
            throw const MarketErrorDto(
              code: MarketErrorCodeDto.invalid,
              message: '坏了',
            );
          }
          return loadedFor(item);
        };
        final n1 = state.watchPreview(v1);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(n1.value.status, MarketPreviewStatus.broken);

        final n2 = state.watchPreview(v2);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          n2.value.status,
          MarketPreviewStatus.ready,
          reason: 'broken old hash must not block new contentHash',
        );
        expect(n2.value.contentHash, v2.contentHash);

        // (b) Old hash v1b in-flight -> new hash v3 arrives and loads independently;
        //     late completion of v1b cannot overwrite v3.
        final v1b = makeMarketTheme(
          id: 't-inflight',
          name: '并发测试',
          authorId: 'a-1',
          authorName: '作者',
          contentHash: marketHash('inflight-v1'),
        );
        final v2b = makeMarketTheme(
          id: 't-inflight',
          name: '并发测试',
          authorId: 'a-1',
          authorName: '作者',
          contentHash: marketHash('inflight-v2'),
        );
        final holdOld = Completer<MarketLoadedItemDto>();
        final holdNew = Completer<MarketLoadedItemDto>();
        core.onLoad = (item) {
          if (item.contentHash == v1b.contentHash) return holdOld.future;
          if (item.contentHash == v2b.contentHash) return holdNew.future;
          return Future.value(loadedFor(item));
        };
        final nOld = state.watchPreview(v1b);
        await tester.pump();
        expect(nOld.value.status, MarketPreviewStatus.loading);

        // New hash v2b arrives while v1b is still in-flight.
        final nNew = state.watchPreview(v2b);
        await tester.pump();
        holdNew.complete(loadedFor(v2b));
        await tester.pump();
        expect(nNew.value.status, MarketPreviewStatus.ready);
        expect(nNew.value.contentHash, v2b.contentHash);

        // Late old response completes; nNew stays on v2b.
        holdOld.complete(loadedFor(v1b));
        await tester.pump();
        expect(nNew.value.contentHash, v2b.contentHash);

        // (c) Old hash queued behind 4 concurrent loads (with another watcher
        //     keeping old hash refcounted) -> new hash queues and loads cleanly.
        final blockers = [
          for (var i = 0; i < 4; i++) Completer<MarketLoadedItemDto>(),
        ];
        final blockerItems = [
          for (var i = 0; i < 4; i++)
            makeMarketTheme(
              id: 't-blk-$i',
              name: '占位 $i',
              authorId: 'a-1',
              authorName: '作者',
              contentHash: marketHash('blk-$i'),
            ),
        ];
        final qOld = makeMarketTheme(
          id: 't-queued',
          name: '排队测试',
          authorId: 'a-1',
          authorName: '作者',
          contentHash: marketHash('queued-v1'),
        );
        final qNew = makeMarketTheme(
          id: 't-queued',
          name: '排队测试',
          authorId: 'a-1',
          authorName: '作者',
          contentHash: marketHash('queued-v2'),
        );
        core.onLoad = (item) {
          for (var i = 0; i < 4; i++) {
            if (item.id == blockerItems[i].id) return blockers[i].future;
          }
          return Future.value(loadedFor(item));
        };
        for (final b in blockerItems) {
          state.watchPreview(b);
        }
        state.watchPreview(qOld); // queued behind 4 blockers
        final nQNew = state.watchPreview(qNew); // new hash must queue separately
        await tester.pump();
        for (var i = 0; i < 4; i++) {
          blockers[i].complete(loadedFor(blockerItems[i]));
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          nQNew.value.status,
          MarketPreviewStatus.ready,
          reason: 'queued old hash must not block new contentHash',
        );
        expect(nQNew.value.contentHash, qNew.contentHash);

        // (d) Card showing ready v2 switches to slow v3 -> keeps showing old
        //     ready picture until v3 arrives (no blank/pulse drop).
        final holdV3 = Completer<MarketLoadedItemDto>();
        core.onLoad = (item) {
          if (item.contentHash == v3.contentHash) return holdV3.future;
          return Future.value(loadedFor(item));
        };
        tester.view.physicalSize = const Size(1200, 840);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        state.debugSetState(items: [v2]);
        await tester.pumpWidget(
          KeyTaoTheme(
            key: UniqueKey(),
            platform: app.info.platform,
            glass: false,
            home: ShellFrame(
              controller: app,
              child: MarketPage(controller: app),
            ),
          ),
        );
        await tester.pump();
        final card = find.byKey(const ValueKey('market-card-t-hash'));
        expect(
          find.descendant(of: card, matching: find.byType(CandidatePanelPreview)),
          findsWidgets,
        );

        // Update item in list to v3 (slow load) -> old picture stays visible!
        state.debugSetState(items: [v3]);
        await tester.pump();
        expect(
          find.descendant(of: card, matching: find.byType(CandidatePanelPreview)),
          findsWidgets,
          reason: 'old ready picture must stay on screen until new hash arrives',
        );
        holdV3.complete(loadedFor(v3));
        await tester.pump();
        expect(
          find.descendant(of: card, matching: find.byType(CandidatePanelPreview)),
          findsWidgets,
        );
      },
    );

    testWidgets(
      'Finding 3: closing detail for offline/uncached card keeps card preview alive after retry',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 840);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        // Simulate offline start so t-01 is mounted while uncached.
        final offlineCore = MarketCore()..offline = true;
        RustLib.dispose();
        RustLib.initMock(api: offlineCore);
        addTearDown(RustLib.dispose);
        final offlineApp = MarketController(BridgePlatform.macOs, offlineCore);
        addTearDown(offlineApp.dispose);
        final state = MarketState.of(offlineApp);
        state.debugSetState(
          items: [offlineCore.themeSeeds.first.item],
          offline: true,
        );

        await tester.pumpWidget(
          KeyTaoTheme(
            key: UniqueKey(),
            platform: offlineApp.info.platform,
            glass: false,
            home: ShellFrame(
              controller: offlineApp,
              child: MarketPage(controller: offlineApp),
            ),
          ),
        );
        await tester.pump();

        // Card is mounted and offline (no CandidatePanelPreview yet).
        final card = find.byKey(const ValueKey('market-card-t-01'));
        expect(card, findsOneWidget);
        expect(
          find.descendant(of: card, matching: find.byType(CandidatePanelPreview)),
          findsNothing,
        );

        // Open detail for t-01, then close it.
        await tester.tap(find.byKey(const ValueKey('market-card-open-t-01')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(DialogPane), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(DialogPane), findsNothing);

        // Network returns and user taps 重试 -> card MUST load its preview!
        offlineCore.offline = false;
        await state.retry();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        expect(
          find.descendant(of: card, matching: find.byType(CandidatePanelPreview)),
          findsWidgets,
          reason: 'card preview notifier must stay alive after detail closes',
        );
      },
    );

    testWidgets(
      'Finding 4: PreviewStage.keyboard header and market headers/buttons have no overflow from 320 px across textScale 1.0..2.0 and light/dark toggle stays tappable',
      (tester) async {
        final core = MarketCore();
        final kbItem = core.keyboardSeeds.first.item;
        final themeItem = core.themeSeeds.first.item;

        for (final width in [320.0, 360.0]) {
          for (final scale in [1.0, 1.5, 2.0]) {
            for (final brightness in [Brightness.light, Brightness.dark]) {
              tester.view.physicalSize = Size(width, 780);
              tester.view.devicePixelRatio = 1.0;
              tester.platformDispatcher.textScaleFactorTestValue = scale;
              addTearDown(tester.view.reset);
              addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

              RustLib.dispose();
              RustLib.initMock(api: core);
              addTearDown(RustLib.dispose);
              final app = MarketController(BridgePlatform.ios, core);
              addTearDown(app.dispose);

              await tester.pumpWidget(
                KeyTaoTheme(
                  key: UniqueKey(),
                  platform: app.info.platform,
                  scheme: brightness == Brightness.dark
                      ? UiColorSchemeDto.dark
                      : UiColorSchemeDto.light,
                  glass: false,
                  home: ShellFrame(
                    controller: app,
                    child: MarketDetailPage(controller: app, item: kbItem),
                  ),
                ),
              );
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 120));

              expect(
                tester.takeException(),
                isNull,
                reason:
                    'keyboard detail overflowed at ${width}px scale=$scale $brightness',
              );

              final toggleLabel =
                  brightness == Brightness.dark ? '预览浅色' : '预览深色';
              final toggledLabel =
                  brightness == Brightness.dark ? '预览深色' : '预览浅色';
              final toggle = find.bySemanticsLabel(toggleLabel);
              expect(toggle, findsOneWidget);
              final rect = tester.getRect(toggle);
              expect(rect.left, greaterThanOrEqualTo(0));
              expect(rect.right, lessThanOrEqualTo(width));
              expect(rect.top, greaterThanOrEqualTo(0));
              expect(rect.bottom, lessThanOrEqualTo(780));

              await tester.tap(toggle);
              await tester.pump();
              expect(
                find.bySemanticsLabel(toggledLabel),
                findsOneWidget,
                reason:
                    'light/dark toggle must stay tappable at ${width}px scale=$scale',
              );
              expect(tester.takeException(), isNull);
            }
          }
        }

        // Check MarketPage, Theme detail, Report dialog, Blocked-authors dialog at 320 px, 1.0..2.0.
        for (final scale in [1.0, 1.5, 2.0]) {
          final (:app, core: _) = await _pumpMarketApp(
            tester,
            platform: BridgePlatform.ios,
            size: const Size(320, 780),
            openMarketDirectly: true,
            textScale: scale,
          );
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            tester.takeException(),
            isNull,
            reason: 'MarketPage overflowed at 320px scale=$scale',
          );

          // Theme detail page at 320 px
          await tester.pumpWidget(
            KeyTaoTheme(
              key: UniqueKey(),
              platform: app.info.platform,
              glass: false,
              home: ShellFrame(
                controller: app,
                child: MarketDetailPage(controller: app, item: themeItem),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(
            tester.takeException(),
            isNull,
            reason: 'MarketDetailPage theme overflowed at 320px scale=$scale',
          );

          // Report dialog & Blocked authors dialog at 320 px
          final ctx = tester.element(find.byType(MarketDetailPage));
          unawaited(showMarketReportDialog(ctx, app, themeItem));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(
            tester.takeException(),
            isNull,
            reason: 'Report dialog overflowed at 320px scale=$scale',
          );
          await tester.tap(find.text('取消'));
          await tester.pump(const Duration(milliseconds: 250));

          await MarketState.of(app).blockAuthor('a-yan', name: '砚台');
          unawaited(showBlockedAuthorsDialog(ctx, app));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          expect(
            tester.takeException(),
            isNull,
            reason: 'Blocked authors dialog overflowed at 320px scale=$scale',
          );
          await tester.tap(find.text('关闭'));
          await tester.pump(const Duration(milliseconds: 250));
        }
      },
    );
  });

  group('Market stats, sorting, likes & compatibility', () {
    test('formatMarketCount formats commas and 万 cleanly without trailing .0', () {
      expect(formatMarketCount(-5), '0');
      expect(formatMarketCount(0), '0');
      expect(formatMarketCount(418), '418');
      expect(formatMarketCount(999), '999');
      expect(formatMarketCount(1000), '1,000');
      expect(formatMarketCount(1286), '1,286');
      expect(formatMarketCount(9999), '9,999');
      expect(formatMarketCount(10000), '1 万');
      expect(formatMarketCount(10999), '1 万');
      expect(formatMarketCount(12000), '1.2 万');
      expect(formatMarketCount(12860), '1.2 万');
      expect(formatMarketCount(20000), '2 万');
      expect(formatMarketCount(105000), '10.5 万');
      expect(formatMarketCount(10000000), '1,000 万');
    });

    testWidgets(
      'card and detail show counts, heart only after download or in marks, never on own items, with exact heights and semantics',
      (tester) async {
        final core = MarketCore();
        core.account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        // t-01 installed & liked in marks; t-02 installed & active & unliked;
        // t-03 not downloaded; t-04 not installed locally but in marks; t-05 own item installed.
        core.seedInstalledTheme('t-01');
        core.seedInstalledTheme('t-02', active: true);
        core.seedInstalledTheme('t-05');
        core.marks['t-01'] = true;
        core.marks['t-02'] = false;
        core.marks['t-04'] = false;
        core.mineItems.add(core.themeSeeds[4].item);

        // PC (pointer) check
        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        app.accountUser = core.account;
        app.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // Counts visible on cards
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-downloads-t-01')),
            matching: find.text('2,316'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-likes-t-01')),
            matching: find.text('418'),
          ),
          findsOneWidget,
        );

        // Heart presence rules
        expect(find.byKey(const ValueKey('market-like-t-01')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-like-t-02')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-like-t-03')), findsNothing);
        expect(find.byKey(const ValueKey('market-like-t-04')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-like-t-05')), findsNothing);

        // PC heart height matches control height (32 px) and stands right of 使用
        final pcHeartRect = tester.getRect(
          find.byKey(const ValueKey('market-like-t-01')),
        );
        expect(pcHeartRect.height, 32.0);
        expect(pcHeartRect.width, 32.0);

        // Semantics labels and toggled states
        final semHandle = tester.ensureSemantics();
        try {
          final likedNode = tester.getSemantics(
            find.byKey(const ValueKey('market-like-t-01')),
          );
          expect(likedNode.label, '取消喜欢');
          expect(likedNode.flagsCollection.isButton, isTrue);
          expect(likedNode.flagsCollection.isToggled.name, 'isTrue');

          final unlikedNode = tester.getSemantics(
            find.byKey(const ValueKey('market-like-t-02')),
          );
          expect(unlikedNode.label, '喜欢');
          expect(unlikedNode.flagsCollection.isButton, isTrue);
          expect(unlikedNode.flagsCollection.isToggled.name, 'isFalse');
        } finally {
          semHandle.dispose();
        }

        // Desktop detail dialog shows stats in author/date line and heart right of main button
        await tester.tap(find.byKey(const ValueKey('market-card-open-t-01')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          find.byKey(const ValueKey('market-detail-downloads-t-01')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('market-detail-likes-t-01')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('market-detail-like-t-01')),
          findsOneWidget,
        );

        // Touch (phone) height = 44 px and detail page has stats + heart
        final (app: phoneApp, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.ios,
          size: const Size(390, 844),
          core: core,
          openMarketDirectly: true,
        );
        phoneApp.accountUser = core.account;
        phoneApp.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final touchHeartRect = tester.getRect(
          find.byKey(const ValueKey('market-like-t-01')),
        );
        expect(touchHeartRect.height, 44.0);
        expect(touchHeartRect.width, 44.0);

        // Open phone detail page
        await tester.tap(find.byKey(const ValueKey('market-card-open-t-01')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(
          find.byKey(const ValueKey('market-detail-downloads-t-01')),
          findsOneWidget,
        );
        final detailHeartRect = tester.getRect(
          find.byKey(const ValueKey('market-detail-like-t-01')),
        );
        expect(detailHeartRect.height, 44.0);
      },
    );

    testWidgets(
      'like updates optimistically, rolls back with toast on refusal, serializes rapid taps to final state, and replaces counts from server',
      (tester) async {
        final core = MarketCore();
        core.account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        core.seedInstalledTheme('t-01');
        core.seedInstalledTheme('t-02');
        // t-01 has no mark yet (simulating old App download); t-02 has a mark.
        core.marks['t-02'] = false;

        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        app.accountUser = core.account;
        app.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // 1. Rapid taps on t-02: tap 1 (like) in flight, tap 2 (unlike), tap 3 (like) ->
        // at most 1 concurrent request, finishes in liked=true with server counts replacing list.
        final firstReq = Completer<MarketItemStatsDto>();
        var callIndex = 0;
        core.onSetLike = (id, liked, reportFirst) {
          callIndex++;
          if (callIndex == 1) return firstReq.future;
          return Future.value(
            MarketItemStatsDto(
              downloadCount: 1900,
              likeCount: liked ? 270 : 269,
              liked: liked,
            ),
          );
        };

        final heart2 = find.byKey(const ValueKey('market-like-t-02'));
        await tester.tap(heart2); // -> true (request 1 starts)
        await tester.pump();
        // Optimistic immediate update: 265 -> 266
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-likes-t-02')),
            matching: find.text('266'),
          ),
          findsOneWidget,
        );
        await tester.tap(heart2); // -> false (queued)
        await tester.pump();
        await tester.tap(heart2); // -> true (replaces queued)
        await tester.pump();
        expect(core.peakActiveLikes, 1);
        expect(core.likeCalls, hasLength(1));

        // Complete request 1 with updated server numbers (1,900 / 270)
        firstReq.complete(
          const MarketItemStatsDto(
            downloadCount: 1900,
            likeCount: 270,
            liked: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(core.peakActiveLikes, 1);
        expect(MarketState.of(app).isLiked(core.themeSeeds[1].item), isTrue);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-downloads-t-02')),
            matching: find.text('1,900'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-likes-t-02')),
            matching: find.text('270'),
          ),
          findsOneWidget,
        );

        // 2. Rapid double tap: like -> unlike ends in false with serialized requests.
        final unlikeHold = Completer<MarketItemStatsDto>();
        final relikeHold = Completer<MarketItemStatsDto>();
        var seq = 0;
        core.onSetLike = (id, liked, _) {
          seq++;
          return seq == 1 ? unlikeHold.future : relikeHold.future;
        };
        await tester.tap(heart2); // -> false
        await tester.pump();
        await tester.tap(heart2); // -> true
        await tester.pump();
        await tester.tap(heart2); // -> false
        await tester.pump();
        expect(core.peakActiveLikes, 1);
        unlikeHold.complete(
          const MarketItemStatsDto(
            downloadCount: 1900,
            likeCount: 269,
            liked: false,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(MarketState.of(app).isLiked(core.themeSeeds[1].item), isFalse);

        // 3. Server refusal rolls back optimistic state and shows normal toast.
        core.onSetLike = null;
        core.likeError = const MarketErrorDto(
          code: MarketErrorCodeDto.rateLimited,
          message: '操作过于频繁，请稍后再试',
          retryAfterSecs: 30,
        );
        await tester.tap(heart2);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(MarketState.of(app).isLiked(core.themeSeeds[1].item), isFalse);
        expect(find.textContaining('操作过于频繁'), findsOneWidget);

        // 4. Liking locally installed item without a mark passes reportDownloadFirst=true.
        core.likeError = null;
        await tester.tap(find.byKey(const ValueKey('market-like-t-01')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(core.likeCalls.last.id, 't-01');
        expect(core.likeCalls.last.liked, isTrue);
        expect(core.likeCalls.last.reportDownloadFirst, isTrue);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'tapping heart while logged out opens login dialog, likes after sign-in, and logout drops marks',
      (tester) async {
        final core = MarketCore();
        core.seedInstalledTheme('t-01');

        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        await tester.pump(const Duration(milliseconds: 100));

        // Heart is shown for locally installed item even while logged out.
        await tester.tap(find.byKey(const ValueKey('market-like-t-01')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // Login dialog opens; no like request was sent yet.
        expect(core.likeCalls, isEmpty);
        expect(
          find.byKey(const ValueKey('login-browser-button')),
          findsOneWidget,
        );

        // Expand password login and submit inside the dialog.
        await tester.tap(find.text('或使用账号密码直接登录'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        final dialogInputs = find.descendant(
          of: find.byType(DialogPane),
          matching: find.byType(EditableText),
        );
        await tester.enterText(dialogInputs.at(0), 'tester');
        await tester.enterText(dialogInputs.at(1), 'secret');
        await tester.tap(
          find.descendant(
            of: find.byType(DialogPane),
            matching: find.widgetWithText(AppButton, '登录'),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(app.accountUser, isNotNull);
        expect(core.marksCalls, greaterThanOrEqualTo(1));
        expect(core.likeCalls.where((c) => c.id == 't-01'), hasLength(1));
        expect(MarketState.of(app).isLiked(core.themeSeeds[0].item), isTrue);

        // Logging out drops marks immediately.
        await app.logout();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(MarketState.of(app).isLiked(core.themeSeeds[0].item), isFalse);
        expect(MarketState.of(app).hasMark('t-01'), isFalse);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'sorting defaults to 下载最多, sits between tabs and search on PC and right of search on phone, keeps query & kind across session, and deduplicates while paging',
      (tester) async {
        final core = MarketCore(pageSize: 6);
        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        await tester.pump(const Duration(milliseconds: 100));

        // Default sort is downloads
        expect(core.listCalls.first.sort, MarketSortDto.downloads);
        final tabsRect = tester.getRect(
          find.byKey(const ValueKey('market-kind-segmented')),
        );
        final sortRect = tester.getRect(
          find.byKey(const ValueKey('market-sort-button')),
        );
        final searchRect = tester.getRect(
          find.byKey(const ValueKey('market-search-field')),
        );
        expect(sortRect.left, greaterThan(tabsRect.right));
        expect(sortRect.right, lessThan(searchRect.left));

        // Enter a search query first
        await tester.enterText(
          find.byKey(const ValueKey('market-search-field')),
          '雨',
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 50));
        expect(MarketState.of(app).submittedQuery, '雨');

        // Open sort menu and pick 喜欢最多
        await tester.tap(find.byKey(const ValueKey('market-sort-button')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('最新'), findsOneWidget);
        expect(find.text('喜欢最多'), findsOneWidget);
        await tester.tap(find.text('喜欢最多'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final afterSort = core.listCalls.last;
        expect(afterSort.sort, MarketSortDto.likes);
        expect(afterSort.query, '雨');
        expect(afterSort.cursor, isNull);
        // Among items matching '雨', 雾竹烟雨 (502 likes) must now come before 青瓷微雨 (418 likes)
        expect(MarketState.of(app).visibleItems.first.id, 't-03');

        // Switching kind to 键盘 preserves sort choice (likes)
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('market-kind-segmented')),
            matching: find.byKey(const ValueKey(MarketKindDto.keyboard)),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(core.listCalls.last.kind, MarketKindDto.keyboard);
        expect(core.listCalls.last.sort, MarketSortDto.likes);
        expect(MarketState.of(app).sort, MarketSortDto.likes);

        // Paging deduplicates overlapping items
        core.onListSorted = (kind, query, cursor, sort) async {
          if (cursor == null) {
            return MarketListPageDto(
              items: [core.themeSeeds[0].item, core.themeSeeds[1].item],
              nextCursor: 'p2',
            );
          }
          return MarketListPageDto(
            items: [core.themeSeeds[1].item, core.themeSeeds[2].item],
            nextCursor: null,
          );
        };
        MarketState.of(app).clearSearch();
        MarketState.of(app).setKind(MarketKindDto.theme);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await MarketState.of(app).loadMore();
        await tester.pump();
        expect(
          MarketState.of(app).visibleItems.map((e) => e.id).toList(),
          ['t-01', 't-02', 't-03'],
        );

        // Phone layout: sort button stands right of search field
        await _pumpMarketApp(
          tester,
          platform: BridgePlatform.ios,
          size: const Size(390, 844),
          openMarketDirectly: true,
        );
        await tester.pump(const Duration(milliseconds: 100));
        final phoneSearchRect = tester.getRect(
          find.byKey(const ValueKey('market-search-field')),
        );
        final phoneSortRect = tester.getRect(
          find.byKey(const ValueKey('market-sort-button')),
        );
        expect(phoneSortRect.left, greaterThanOrEqualTo(phoneSearchRect.right));
        expect(phoneSortRect.top, closeTo(phoneSearchRect.top, 2.0));
      },
    );

    testWidgets(
      'old server without new endpoints (404 marks and no stats fields) shows no hearts and no error',
      (tester) async {
        final core = MarketCore()..statsSupported = false;
        core.account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        core.seedInstalledTheme('t-01');
        core.seedInstalledTheme('t-02', active: true);

        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        app.accountUser = core.account;
        app.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.byKey(const ValueKey('market-card-t-01')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-like-t-01')), findsNothing);
        expect(find.byKey(const ValueKey('market-like-t-02')), findsNothing);
        expect(find.byKey(const ValueKey('market-card-downloads-t-01')), findsNothing);
        expect(find.byType(NoticeBanner), findsNothing);
      },
    );

    testWidgets(
      'failed download report retries once on reopening market, updates card count, and never delays list or shows an error',
      (tester) async {
        final core = MarketCore();
        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        await tester.pump(const Duration(milliseconds: 100));

        // Opened once -> flushed once; switching kind does not flush again.
        expect(core.reportPendingDownloadsCalls, 1);
        MarketState.of(app).setKind(MarketKindDto.keyboard);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        MarketState.of(app).setKind(MarketKindDto.theme);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(core.reportPendingDownloadsCalls, 1);

        // Card t-03 initially shows 1,530 downloads.
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-downloads-t-03')),
            matching: find.text('1,530'),
          ),
          findsOneWidget,
        );

        // Fail the immediate download report; installation still succeeds silently and keeps pending.
        core.downloadReportError = const MarketErrorDto(
          code: MarketErrorCodeDto.unavailable,
          message: '服务暂时不可用',
        );
        final card3 = find.byKey(const ValueKey('market-card-t-03'));
        await tester.tap(find.descendant(of: card3, matching: find.text('下载')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        expect(find.descendant(of: card3, matching: find.text('使用')), findsOneWidget);
        expect(find.byType(NoticeBanner), findsNothing);
        expect(core.pendingDownloadReports, contains('t-03'));
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-downloads-t-03')),
            matching: find.text('1,530'),
          ),
          findsOneWidget,
        );

        // Recover server, leave market, and reopen it while holding the background flush
        // to prove the list renders without waiting for pending reports.
        core.downloadReportError = null;
        final flushGate = Completer<void>();
        var pendingBatchRuns = 0;
        core.onReportPendingDownloads = () async {
          pendingBatchRuns++;
          await flushGate.future;
          final stats = await core.noSuchMethod(
                Invocation.method(#crateApiMarketMarketRecordDownload, const [], {
                  #id: 't-03',
                }),
              )
              as MarketItemStatsDto;
          return {'t-03': stats};
        };

        app.selectPage(AppPage.skin);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        app.selectPage(AppPage.market);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // Card is already visible while the background report is still in flight.
        expect(find.byKey(const ValueKey('market-card-t-03')), findsOneWidget);
        expect(pendingBatchRuns, 1);
        expect(core.reportPendingDownloadsCalls, 2);

        // Complete the background flush -> card download count updates to 1,531.
        flushGate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(core.pendingDownloadReports, isEmpty);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-downloads-t-03')),
            matching: find.text('1,531'),
          ),
          findsOneWidget,
        );
        expect(find.byType(NoticeBanner), findsNothing);

        // Reopening on a fresh session after an error in reportPendingDownloads shows no error banner.
        core.onReportPendingDownloads = () async {
          throw const MarketErrorDto(
            code: MarketErrorCodeDto.offline,
            message: '网络不可用',
          );
        };
        await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byKey(const ValueKey('market-card-t-03')), findsOneWidget);
        expect(find.byType(NoticeBanner), findsNothing);
      },
    );

    testWidgets(
      'download always reports even when alreadyInstalled and in marks, and own items count while keeping like hidden',
      (tester) async {
        final core = MarketCore();
        core.account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        core.seedInstalledTheme('t-01');
        core.marks['t-01'] = false;
        core.mineItems.add(core.themeSeeds[4].item); // t-05 is own item (874 downloads)

        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        app.accountUser = core.account;
        app.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // 1. Downloading an alreadyInstalled item that is also in marks still reports.
        final state = MarketState.of(app);
        final res = await state.download(core.themeSeeds[0].item);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(res?.disposition, 'alreadyInstalled');
        expect(core.downloadReportCalls, contains('t-01'));

        // 2. Downloading an own item reports and updates the card count, while heart stays hidden.
        final card5 = find.byKey(const ValueKey('market-card-t-05'));
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-downloads-t-05')),
            matching: find.text('874'),
          ),
          findsOneWidget,
        );
        await tester.tap(find.descendant(of: card5, matching: find.text('下载')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        expect(core.downloadReportCalls, contains('t-05'));
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-downloads-t-05')),
            matching: find.text('875'),
          ),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('market-like-t-05')), findsNothing);
      },
    );

    testWidgets(
      'installed and active cards with heart buttons have no overflow at 320 px and 200% text scale',
      (tester) async {
        final core = MarketCore();
        core.account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        core.seedInstalledTheme('t-01');
        core.seedInstalledTheme('t-02', active: true);
        core.marks['t-01'] = true;
        core.marks['t-02'] = false;

        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.ios,
          size: const Size(320, 780),
          core: core,
          openMarketDirectly: true,
          textScale: 2.0,
        );
        app.accountUser = core.account;
        app.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('market-like-t-01')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-like-t-02')), findsOneWidget);

        // Open detail page at 320 px @ 2.0 scale with stats + heart
        await tester.tap(find.byKey(const ValueKey('market-card-open-t-01')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('market-detail-like-t-01')), findsOneWidget);
      },
    );

    testWidgets(
      'market theme card renders cached preview picture when present and falls back cleanly without it',
      (tester) async {
        final previewDir = Directory.systemTemp.createTempSync('keytao-card-pic-');
        addTearDown(() => previewDir.deleteSync(recursive: true));
        final fullDir = Directory.systemTemp.createTempSync('keytao-card-full-');
        addTearDown(() => fullDir.deleteSync(recursive: true));

        final cachedPicId = 'custom-${'1' * 64}';
        final missingPicId = 'custom-${'2' * 64}';
        final cachedJpg = File('${previewDir.path}/$cachedPicId.jpg');
        File('../crates/keytao-theme/backgrounds/ridge-day.jpg')
            .copySync(cachedJpg.path);

        MarketItemDto makeItem(String id, String name, String picId) =>
            MarketItemDto(
              id: id,
              kind: MarketKindDto.theme,
              name: name,
              description: '',
              author: const MarketAuthorDto(id: 'a1', name: '键友'),
              formatVersion: 3,
              contentHash: '${id.codeUnits.first}'.padRight(64, '0'),
              contentBytes: BigInt.from(512),
              publishedAt: '2027-01-02T00:00:00Z',
              pictures: [
                MarketPictureDto(
                  id: picId,
                  url: 'https://dl.keytao.rea.ink/market/pictures/$id.jpg',
                  previewUrl:
                      'https://dl.keytao.rea.ink/market/pictures/$id-480.jpg',
                  bytes: BigInt.from(20480),
                  width: 800,
                  height: 600,
                ),
              ],
            );

        final withPic = makeItem('t-pic-ok', '有图主题', cachedPicId);
        final withoutPic = makeItem('t-pic-miss', '无缓存图主题', missingPicId);

        final core = MarketCore(
          themeSeeds: [
            MarketSeedItem(item: withPic, backingThemeId: 'keytao.peach'),
            MarketSeedItem(item: withoutPic, backingThemeId: 'keytao.peach'),
          ],
        );
        core.onLoad = (item) async {
          final backing = core.find('keytao.peach');
          final picId = item.pictures.first.id;
          Map<String, dynamic> withCustomBg(Map<String, dynamic> raw) {
            final copy = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
            (copy['panel'] as Map)['backgroundImage'] = picId;
            ((copy['mobile'] as Map)['keyboard'] as Map)['backgroundImage'] =
                picId;
            final font = copy['font'];
            if (font is Map && font['effectiveFamily'] == null) {
              font['effectiveFamily'] = 'packages/forui/Inter';
            }
            return copy;
          }

          return MarketLoadedItemDto(
            kind: MarketKindDto.theme,
            contentHash: item.contentHash,
            fromCache: false,
            lightPreviewJson: jsonEncode(withCustomBg(backing.looks['light'])),
            darkPreviewJson: jsonEncode(withCustomBg(backing.looks['dark'])),
            pictureCacheDir: previewDir.path,
          );
        };
        core.onLoadPictures = (item, full) async => MarketLoadedPicturesDto(
          dir: full ? fullDir.path : previewDir.path,
          changed: false,
        );

        await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        FileImage? unwrapFileImage(ImageProvider provider) => switch (provider) {
          final FileImage file => file,
          final ResizeImage resized => unwrapFileImage(resized.imageProvider),
          final CoverResizeImage covered => unwrapFileImage(
            covered.imageProvider,
          ),
          _ => null,
        };

        // Card with cached preview picture renders Image backed by previewDir/<id>.jpg.
        final okCardImages = tester
            .widgetList<Image>(
              find.descendant(
                of: find.byKey(const ValueKey('market-card-t-pic-ok')),
                matching: find.byType(Image),
              ),
            )
            .map((img) => unwrapFileImage(img.image)?.file.path)
            .whereType<String>()
            .toList();
        expect(okCardImages, isNotEmpty);
        expect(okCardImages, everyElement(cachedJpg.path));

        // Card without cached preview picture renders cleanly with no Image and no error.
        final missCardImages = tester.widgetList<Image>(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-t-pic-miss')),
            matching: find.byType(Image),
          ),
        );
        expect(missCardImages, isEmpty);
        expect(tester.takeException(), isNull);

        // Cards requested preview pictures only (full: false).
        expect(
          core.loadPictureCalls,
          containsAll([
            (id: 't-pic-ok', full: false),
            (id: 't-pic-miss', full: false),
          ]),
        );
        expect(
          core.loadPictureCalls.where((c) => c.full),
          isEmpty,
        );

        // Opening detail requests full pictures (full: true).
        await tester.tap(find.byKey(const ValueKey('market-card-open-t-pic-ok')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          core.loadPictureCalls,
          contains((id: 't-pic-ok', full: true)),
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'repair F08: caps concurrent marketLoadPictures to 4, detail loads full only, card uses full when no preview',
      (tester) async {
        final fullDir = Directory.systemTemp.createTempSync('keytao-f08-full-');
        addTearDown(() => fullDir.deleteSync(recursive: true));
        final seeds = <MarketSeedItem>[];
        for (var i = 0; i < 16; i++) {
          final id = 't-p${i.toString().padLeft(2, '0')}';
          final picId = 'custom-${i.toRadixString(16).padLeft(64, '0')}';
          seeds.add(
            MarketSeedItem(
              backingThemeId: 'keytao.peach',
              item: MarketItemDto(
                id: id,
                kind: MarketKindDto.theme,
                name: '有图主题 $i',
                description: '',
                author: const MarketAuthorDto(id: 'a1', name: '键友'),
                formatVersion: 3,
                contentHash: marketHash('f08-$id'),
                contentBytes: BigInt.from(512),
                publishedAt: '2027-01-02T00:00:00Z',
                pictures: [
                  MarketPictureDto(
                    id: picId,
                    url: 'https://dl.keytao.rea.ink/market/pictures/$id.jpg',
                    previewUrl:
                        'https://dl.keytao.rea.ink/market/pictures/$id-480.jpg',
                    bytes: BigInt.from(2048),
                    width: 64,
                    height: 64,
                  ),
                ],
              ),
            ),
          );
        }

        var activePics = 0;
        var peakPics = 0;
        final picGates = <Completer<MarketLoadedPicturesDto>>[];
        final core = MarketCore(themeSeeds: seeds);
        core.onLoadPictures = (item, full) {
          activePics++;
          if (activePics > peakPics) peakPics = activePics;
          final c = Completer<MarketLoadedPicturesDto>();
          picGates.add(c);
          return c.future.whenComplete(() => activePics--);
        };

        await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(
          peakPics,
          lessThanOrEqualTo(4),
          reason: 'MarketState must cap concurrent marketLoadPictures to 4',
        );
        while (picGates.isNotEmpty) {
          final batch = List<Completer<MarketLoadedPicturesDto>>.of(picGates);
          picGates.clear();
          for (final g in batch) {
            if (!g.isCompleted) {
              g.complete(const MarketLoadedPicturesDto(dir: '', changed: false));
            }
          }
          await tester.pump();
        }

        // Detail opened on an unloaded item must load ONLY full pictures (never full: false).
        final detailItem = seeds.first.item;
        final detailPicFile = File('${fullDir.path}/${detailItem.pictures.first.id}.jpg');
        detailPicFile.writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]);
        final core2 = MarketCore(themeSeeds: [seeds.first]);
        core2.onLoadPictures = (item, full) async => MarketLoadedPicturesDto(
          dir: full ? fullDir.path : '',
          changed: true,
        );
        RustLib.dispose();
        RustLib.initMock(api: core2);
        final app2 = MarketController(BridgePlatform.macOs, core2);
        addTearDown(app2.dispose);
        final state2 = MarketState.of(app2);
        state2.requestDetailPreview(detailItem);
        final notifier = state2.watchPreview(detailItem, full: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          core2.loadPictureCalls,
          [(id: detailItem.id, full: true)],
          reason: 'Opening detail for an unloaded card must load full pictures only',
        );
        expect(
          notifier.value.cardPictureDirs,
          contains(fullDir.path),
          reason: 'Card must use full pictures when it has no small preview pictures',
        );
        state2.releasePreview(detailItem, full: true);
      },
    );

    testWidgets(
      'repair2 F01a: LRU eviction while picture load is in flight does not leave card permanently blank',
      (tester) async {
        final fullDir = Directory.systemTemp.createTempSync('keytao-r2-f01a-full-');
        final previewDir = Directory.systemTemp.createTempSync('keytao-r2-f01a-prev-');
        addTearDown(() {
          fullDir.deleteSync(recursive: true);
          previewDir.deleteSync(recursive: true);
        });
        final seeds = <MarketSeedItem>[
          for (var i = 0; i < 27; i++)
            MarketSeedItem(
              backingThemeId: 'keytao.peach',
              item: MarketItemDto(
                id: 't-lru-${i.toString().padLeft(2, '0')}',
                kind: MarketKindDto.theme,
                name: 'LRU主题 $i',
                description: '',
                author: const MarketAuthorDto(id: 'a1', name: '键友'),
                formatVersion: 3,
                contentHash: marketHash('r2-lru-$i'),
                contentBytes: BigInt.from(512),
                publishedAt: '2027-01-02T00:00:00Z',
                pictures: i == 0
                    ? [
                        MarketPictureDto(
                          id: 'custom-${'a' * 64}',
                          url: 'https://dl.keytao.rea.ink/market/pictures/a.jpg',
                          previewUrl:
                              'https://dl.keytao.rea.ink/market/pictures/a-480.jpg',
                          bytes: BigInt.from(2048),
                          width: 64,
                          height: 64,
                        ),
                      ]
                    : const [],
              ),
            ),
        ];
        final gate0 = Completer<MarketLoadedPicturesDto>();
        final core = MarketCore(themeSeeds: seeds);
        core.onLoadPictures = (item, full) {
          if (item.id == 't-lru-00' && full && !gate0.isCompleted) {
            return gate0.future;
          }
          return Future.value(
            MarketLoadedPicturesDto(
              dir: full ? fullDir.path : previewDir.path,
              changed: true,
            ),
          );
        };
        RustLib.dispose();
        RustLib.initMock(api: core);
        final app = MarketController(BridgePlatform.macOs, core);
        addTearDown(app.dispose);
        final state = MarketState.of(app);

        final target = seeds.first.item;
        state.requestDetailPreview(target);
        state.watchPreview(target, full: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(core.loadPictureCalls, [(id: 't-lru-00', full: true)]);

        // Unmount target, evict it from the 24-entry LRU cache while full load is still in flight.
        state.releasePreview(target, full: true);
        for (var i = 1; i <= 25; i++) {
          final item = seeds[i].item;
          state.watchPreview(item);
          await tester.pump();
          state.releasePreview(item);
        }
        await tester.pump(const Duration(milliseconds: 50));

        // Now complete the in-flight full picture load AFTER LRU eviction.
        gate0.complete(MarketLoadedPicturesDto(dir: fullDir.path, changed: true));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Scroll back to target as a card -> MUST load pictures again!
        core.loadPictureCalls.clear();
        state.watchPreview(target);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          core.loadPictureCalls,
          [(id: 't-lru-00', full: false)],
          reason: 'Returning to an LRU-evicted item must reload its pictures',
        );
        state.releasePreview(target);
      },
    );

    testWidgets(
      'repair2 F01b: cache file removed and rewritten at same path is reloaded and decoded by Image',
      (tester) async {
        final previewDir =
            Directory.systemTemp.createTempSync('keytao-r2-f01b-prev-');
        addTearDown(() => previewDir.deleteSync(recursive: true));
        final picId = 'custom-${'b' * 64}';
        final picFile = File('${previewDir.path}/$picId.jpg');
        final sampleBytes =
            File('../crates/keytao-theme/backgrounds/ridge-day.jpg')
                .readAsBytesSync();
        picFile.writeAsBytesSync(sampleBytes);

        final item = MarketItemDto(
          id: 't-samepath',
          kind: MarketKindDto.theme,
          name: '同路径重载主题',
          description: '',
          author: const MarketAuthorDto(id: 'a1', name: '键友'),
          formatVersion: 3,
          contentHash: marketHash('r2-samepath'),
          contentBytes: BigInt.from(512),
          publishedAt: '2027-01-02T00:00:00Z',
          pictures: [
            MarketPictureDto(
              id: picId,
              url: 'https://dl.keytao.rea.ink/market/pictures/b.jpg',
              previewUrl: 'https://dl.keytao.rea.ink/market/pictures/b-480.jpg',
              bytes: BigInt.from(sampleBytes.length),
              width: 320,
              height: 240,
            ),
          ],
        );

        final core = MarketCore(
          themeSeeds: [MarketSeedItem(item: item, backingThemeId: 'keytao.peach')],
        );
        core.onLoad = (loadedItem) async {
          final backing = core.find('keytao.peach');
          Map<String, dynamic> withBg(Map<String, dynamic> raw) {
            final copy = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
            (copy['panel'] as Map)['backgroundImage'] = picId;
            ((copy['mobile'] as Map)['keyboard'] as Map)['backgroundImage'] =
                picId;
            final font = copy['font'];
            if (font is Map && font['effectiveFamily'] == null) {
              font['effectiveFamily'] = 'packages/forui/Inter';
            }
            return copy;
          }

          return MarketLoadedItemDto(
            kind: MarketKindDto.theme,
            contentHash: loadedItem.contentHash,
            fromCache: false,
            lightPreviewJson: jsonEncode(withBg(backing.looks['light'])),
            darkPreviewJson: jsonEncode(withBg(backing.looks['dark'])),
            pictureCacheDir: previewDir.path,
          );
        };
        resetThemeBackgroundImageCacheForTest();
        addTearDown(resetThemeBackgroundImageCacheForTest);
        Completer<MarketLoadedPicturesDto>? reloadGate;
        core.onLoadPictures = (loadedItem, full) {
          if (reloadGate case final gate?) return gate.future;
          return Future.value(
            MarketLoadedPicturesDto(dir: previewDir.path, changed: false),
          );
        };

        late MarketController app;
        await tester.runAsync(() async {
          final pumped = await _pumpMarketApp(
            tester,
            platform: BridgePlatform.macOs,
            size: const Size(1200, 840),
            core: core,
            openMarketDirectly: true,
          );
          app = pumped.app;
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump();
        await tester.pump();

        final cardFinder = find.byKey(const ValueKey('market-card-t-samepath'));
        expect(
          find.descendant(of: cardFinder, matching: find.byType(RawImage)),
          findsAtLeastNWidgets(1),
          reason: 'Initial cached preview image must decode into a RawImage',
        );

        // Simulate cache eviction on disk + memory eviction, then switch away and back.
        picFile.deleteSync();
        PaintingBinding.instance.imageCache.clear();
        reloadGate = Completer<MarketLoadedPicturesDto>();

        final state = MarketState.of(app);
        await tester.runAsync(() async {
          state.setKind(MarketKindDto.keyboard);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          state.setKind(MarketKindDto.theme);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump();
        await tester.pump();

        // File is missing right now -> Image errored -> no RawImage decoded.
        expect(
          find.descendant(of: cardFinder, matching: find.byType(RawImage)),
          findsNothing,
        );

        // Now Rust downloads the picture again to the exact same path!
        final gate = reloadGate;
        await tester.runAsync(() async {
          picFile.writeAsBytesSync(sampleBytes);
          gate.complete(
            MarketLoadedPicturesDto(dir: previewDir.path, changed: true),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        });
        await tester.pump();
        await tester.pump();

        expect(
          find.descendant(of: cardFinder, matching: find.byType(RawImage)),
          findsAtLeastNWidgets(1),
          reason: 'Re-downloaded file at the same path must resolve and show a RawImage',
        );
      },
    );

    testWidgets(
      'repair2 F01c: scrolling back with unchanged picture cache does not notify or rebuild',
      (tester) async {
        final previewDir =
            Directory.systemTemp.createTempSync('keytao-r2-f01c-prev-');
        addTearDown(() => previewDir.deleteSync(recursive: true));
        final picId = 'custom-${'c' * 64}';
        final item = MarketItemDto(
          id: 't-norebuild',
          kind: MarketKindDto.theme,
          name: '不重建主题',
          description: '',
          author: const MarketAuthorDto(id: 'a1', name: '键友'),
          formatVersion: 3,
          contentHash: marketHash('r2-norebuild'),
          contentBytes: BigInt.from(512),
          publishedAt: '2027-01-02T00:00:00Z',
          pictures: [
            MarketPictureDto(
              id: picId,
              url: 'https://dl.keytao.rea.ink/market/pictures/c.jpg',
              previewUrl: 'https://dl.keytao.rea.ink/market/pictures/c-480.jpg',
              bytes: BigInt.from(1024),
              width: 64,
              height: 64,
            ),
          ],
        );
        final core = MarketCore(
          themeSeeds: [MarketSeedItem(item: item, backingThemeId: 'keytao.peach')],
        );
        core.onLoadPictures = (loadedItem, full) async =>
            MarketLoadedPicturesDto(dir: previewDir.path, changed: false);

        RustLib.dispose();
        RustLib.initMock(api: core);
        final app = MarketController(BridgePlatform.macOs, core);
        addTearDown(app.dispose);
        final state = MarketState.of(app);

        final notifier = state.watchPreview(item);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(notifier.value.previewPictureDir, previewDir.path);
        final revAfterInitial = notifier.value.pictureRevision;

        var notifications = 0;
        notifier.addListener(() => notifications++);

        // Scroll off and back: directory is unchanged and no file was written -> must NOT notify or bump revision.
        state.releasePreview(item);
        state.watchPreview(item);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          notifications,
          0,
          reason: 'Scrolling back when no picture file changed must not rebuild',
        );
        expect(notifier.value.pictureRevision, revAfterInitial);
        state.releasePreview(item);
      },
    );

    testWidgets(
      'repair2 F02: opening and closing detail before load finishes still loads card small pictures',
      (tester) async {
        final previewDir =
            Directory.systemTemp.createTempSync('keytao-r2-f02-prev-');
        addTearDown(() => previewDir.deleteSync(recursive: true));
        final item = MarketItemDto(
          id: 't-quick-detail',
          kind: MarketKindDto.theme,
          name: '快开详情主题',
          description: '',
          author: const MarketAuthorDto(id: 'a1', name: '键友'),
          formatVersion: 3,
          contentHash: marketHash('r2-f02'),
          contentBytes: BigInt.from(512),
          publishedAt: '2027-01-02T00:00:00Z',
          pictures: [
            MarketPictureDto(
              id: 'custom-${'d' * 64}',
              url: 'https://dl.keytao.rea.ink/market/pictures/d.jpg',
              previewUrl: 'https://dl.keytao.rea.ink/market/pictures/d-480.jpg',
              bytes: BigInt.from(1024),
              width: 64,
              height: 64,
            ),
          ],
        );

        final loadGate = Completer<MarketLoadedItemDto>();
        final core = MarketCore(
          themeSeeds: [MarketSeedItem(item: item, backingThemeId: 'keytao.peach')],
        );
        final backing = core.find('keytao.peach');
        core.onLoad = (_) => loadGate.future;
        core.onLoadPictures = (_, full) async =>
            MarketLoadedPicturesDto(dir: previewDir.path, changed: true);

        RustLib.dispose();
        RustLib.initMock(api: core);
        final app = MarketController(BridgePlatform.macOs, core);
        addTearDown(app.dispose);
        final state = MarketState.of(app);

        // Card mounts -> starts marketLoad.
        state.watchPreview(item);
        await tester.pump();

        // Detail opens then closes BEFORE marketLoad completes.
        state.requestDetailPreview(item);
        state.watchPreview(item, full: true);
        state.releasePreview(item, full: true);

        // Now marketLoad completes -> still-mounted card must get its small pictures!
        loadGate.complete(
          MarketLoadedItemDto(
            kind: MarketKindDto.theme,
            contentHash: item.contentHash,
            fromCache: false,
            lightPreviewJson: jsonEncode(backing.looks['light']),
            darkPreviewJson: jsonEncode(backing.looks['dark']),
            pictureCacheDir: previewDir.path,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(
          core.loadPictureCalls,
          [(id: 't-quick-detail', full: false)],
          reason: 'Still-mounted card must get small pictures after detail closes',
        );

        // Also when JSON is already cached and detail opens + closes while still mounted,
        // the card must get its small pictures after detail closes.
        core.loadPictureCalls.clear();
        state.requestDetailPreview(item);
        state.watchPreview(item, full: true);
        state.releasePreview(item, full: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          core.loadPictureCalls,
          [(id: 't-quick-detail', full: false)],
          reason: 'Closing detail on a cached item must still load small pictures for the mounted card',
        );
        state.releasePreview(item);
      },
    );

    testWidgets(
      'repair2 F03: retry and refresh load pictures for cached mounted cards after offline without double-loading initially',
      (tester) async {
        final previewDir =
            Directory.systemTemp.createTempSync('keytao-r2-f03-prev-');
        addTearDown(() => previewDir.deleteSync(recursive: true));
        final item = MarketItemDto(
          id: 't-offline-pic',
          kind: MarketKindDto.theme,
          name: '离线恢复图片主题',
          description: '',
          author: const MarketAuthorDto(id: 'a1', name: '键友'),
          formatVersion: 3,
          contentHash: marketHash('r2-f03'),
          contentBytes: BigInt.from(512),
          publishedAt: '2027-01-02T00:00:00Z',
          pictures: [
            MarketPictureDto(
              id: 'custom-${'f' * 64}',
              url: 'https://dl.keytao.rea.ink/market/pictures/f.jpg',
              previewUrl: 'https://dl.keytao.rea.ink/market/pictures/f-480.jpg',
              bytes: BigInt.from(1024),
              width: 64,
              height: 64,
            ),
          ],
        );

        final core = MarketCore(
          themeSeeds: [MarketSeedItem(item: item, backingThemeId: 'keytao.peach')],
        );
        core.onLoadPictures = (_, full) async =>
            MarketLoadedPicturesDto(dir: previewDir.path, changed: true);

        final (:app, core: _) = await _pumpMarketApp(
          tester,
          platform: BridgePlatform.macOs,
          size: const Size(1200, 840),
          core: core,
          openMarketDirectly: true,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // Normal initial first-page load must not double-load preview or pictures.
        expect(core.loadPictureCalls, [(id: 't-offline-pic', full: false)]);

        // Go offline -> refresh fails -> offline = true, card stays mounted with cached JSON.
        final state = MarketState.of(app);
        core.offline = true;
        await state.refresh();
        await tester.pump();
        expect(state.offline, isTrue);

        // Network returns -> retry() must re-ask mounted cached card for its pictures.
        core.offline = false;
        core.loadPictureCalls.clear();
        await state.retry();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          core.loadPictureCalls,
          [(id: 't-offline-pic', full: false)],
          reason: 'retry() after offline must re-load pictures for cached mounted cards',
        );

        // Go offline again -> recover via refresh() (pull-to-refresh) -> must also re-ask pictures.
        core.offline = true;
        await state.refresh();
        await tester.pump();
        expect(state.offline, isTrue);

        core.offline = false;
        core.loadPictureCalls.clear();
        await state.refresh();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          core.loadPictureCalls,
          [(id: 't-offline-pic', full: false)],
          reason: 'refresh() after offline must re-load pictures for cached mounted cards',
        );
      },
    );

    test(
      'repair2 F09: 429 rate-limited message cuts trailing 请稍后再试 before waiting time',
      () {
        expect(
          classifyMarketError(
            const MarketErrorDto(
              code: MarketErrorCodeDto.rateLimited,
              message: '上传过于频繁，请稍后再试',
              retryAfterSecs: 35 * 60 + 8,
            ),
          ).message,
          '上传过于频繁，请等待 35 分 8 秒后重试',
        );
        expect(
          classifyMarketError(
            const MarketErrorDto(
              code: MarketErrorCodeDto.rateLimited,
              message: '上传过于频繁，请稍后再试。',
              retryAfterSecs: 35 * 60 + 8,
            ),
          ).message,
          '上传过于频繁，请等待 35 分 8 秒后重试',
        );
        expect(
          classifyMarketError(
            const MarketErrorDto(
              code: MarketErrorCodeDto.rateLimited,
              message: '上传过于频繁，请稍后再试',
            ),
          ).message,
          '上传过于频繁，请稍后再试',
        );
        expect(
          classifyMarketError(
            const MarketErrorDto(
              code: MarketErrorCodeDto.rateLimited,
              message: '上传过于频繁',
              retryAfterSecs: 90,
            ),
          ).message,
          '上传过于频繁，请等待 1 分 30 秒后重试',
        );
      },
    );
  });
}

class _OpaqueFailure {}
