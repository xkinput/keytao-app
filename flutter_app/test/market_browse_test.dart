import 'dart:async';

import 'package:flutter/gestures.dart';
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
    show notifyMarketCatalogChanged;
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart'
    show CandidatePanelPreview;
import 'package:keytao/src/ui/features/skin/skin_page.dart';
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
  app.selectPage(AppPage.skin);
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
  await tester.pump(const Duration(milliseconds: 50));

  if (openMarketDirectly) {
    unawaited(openMarket(tester.element(find.byType(SkinPage)), app));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }
  return (app: app, core: marketCore);
}

void main() {
  group('Market entry & search index', () {
    testWidgets('desktop shows header entry and opens market page', (
      tester,
    ) async {
      await _pumpMarketApp(tester, size: const Size(1200, 840));

      final entry = find.byKey(const ValueKey('market-entry-top'));
      expect(entry, findsOneWidget);
      expect(find.byKey(const ValueKey('market-entry-row')), findsNothing);
      expect(find.text('在线市场'), findsOneWidget);

      await tester.tap(entry);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(MarketPage), findsOneWidget);
    });

    testWidgets('narrow window shows full-width entry row below title bar', (
      tester,
    ) async {
      await _pumpMarketApp(
        tester,
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
      );

      final row = find.byKey(const ValueKey('market-entry-row'));
      expect(row, findsOneWidget);
      expect(find.byKey(const ValueKey('market-entry-top')), findsNothing);

      final rect = tester.getRect(row);
      expect(rect.width, greaterThan(340));
      final stage = find.byType(PreviewStage).first;
      expect(rect.bottom, lessThanOrEqualTo(tester.getRect(stage).top));
    });

    testWidgets('entry awning lifts 1 px on hover and stays still under reduced motion', (
      tester,
    ) async {
      // Normal motion
      await _pumpMarketApp(tester, size: const Size(1200, 840));
      final entry = find.byKey(const ValueKey('market-entry-top'));
      expect(entry, findsOneWidget);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(entry));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.byKey(const ValueKey('market-store-awning-lifted')),
        findsOneWidget,
      );
      await mouse.removePointer();
      await tester.pump();

      // Reduced motion
      await _pumpMarketApp(
        tester,
        size: const Size(1200, 840),
        disableAnimations: true,
      );
      final entryReduced = find.byKey(const ValueKey('market-entry-top'));
      final mouse2 = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse2.removePointer);
      await mouse2.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse2.moveTo(tester.getCenter(entryReduced));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.byKey(const ValueKey('market-store-awning-lifted')),
        findsNothing,
      );
    });

    testWidgets('search index contains 在线市场 entry under 皮肤与键盘', (
      tester,
    ) async {
      final (:app, :core) = await _pumpMarketApp(tester);
      final entries = buildSearchIndex(app);
      final marketEntry = entries.where((e) => e.id == 'page:market').firstOrNull;
      expect(marketEntry, isNotNull);
      expect(marketEntry!.name, '在线市场');
      expect(marketEntry.path, '皮肤与键盘');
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

      final localCopy = core.fork(core.find('keytao.art-ink'), name: '雾竹烟雨');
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

        expect(find.bySemanticsLabel('返回'), findsOneWidget);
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
      'Finding 2: 使用 appears only after library refresh finishes and immediate press never throws; busy library disables/waits for themes and keyboards',
      (tester) async {
        // Theme: slow themeLibraryAction must finish BEFORE button flips to 使用.
        final core = MarketCore();
        final themeSyncGate = Completer<void>();
        final app = _DelayedThemeMarketController(
          BridgePlatform.macOs,
          core,
          themeLibraryHold: themeSyncGate,
        );
        tester.view.physicalSize = const Size(1200, 840);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        RustLib.dispose();
        RustLib.initMock(api: core);
        addTearDown(RustLib.dispose);
        addTearDown(app.dispose);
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
        await tester.pump(const Duration(milliseconds: 100));

        final card = find.byKey(const ValueKey('market-card-t-01'));
        await tester.tap(find.descendant(of: card, matching: find.text('下载')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // While themeLibraryAction is still running, button must NOT be 使用 yet.
        expect(
          find.descendant(of: card, matching: find.text('使用')),
          findsNothing,
          reason: '使用 must not appear while theme library refresh is running',
        );
        expect(
          find.descendant(of: card, matching: find.text('下载中')),
          findsOneWidget,
        );

        // Complete library refresh -> 使用 appears and immediate tap succeeds cleanly!
        themeSyncGate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.descendant(of: card, matching: find.text('使用')),
          findsOneWidget,
        );
        await tester.tap(find.descendant(of: card, matching: find.text('使用')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull);
        expect(
          find.descendant(of: card, matching: find.text('使用中')),
          findsOneWidget,
        );

        // Theme library busy with something else -> button disabled; direct useItem waits.
        final item2 = core.themeSeeds[1].item;
        core.seedInstalledTheme(item2.id);
        await MarketState.of(app).syncLocalState();
        await tester.pump();
        app.setBusyThemeForTest(true);
        await tester.pump();
        final card2 = find.byKey(const ValueKey('market-card-t-02'));
        final useBtn2 = tester.widget<AppButton>(
          find.descendant(
            of: card2,
            matching: find.widgetWithText(AppButton, '使用'),
          ),
        );
        expect(useBtn2.onPress, isNull);

        final pendingUse = MarketState.of(app).useItem(item2);
        await tester.pump();
        app.setBusyThemeForTest(false);
        expect(await pendingUse, isTrue);
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.descendant(of: card2, matching: find.text('使用中')),
          findsOneWidget,
        );

        // Keyboard: slow keyboard library refresh keeps 下载中; busy waits cleanly.
        final kbGate = Completer<void>();
        core.keyboardLibraryHold = kbGate;
        await tester.tap(find.byKey(const ValueKey(MarketKindDto.keyboard)));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final kbCard = find.byKey(const ValueKey('market-card-k-01'));
        await tester.tap(
          find.descendant(of: kbCard, matching: find.text('下载')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.descendant(of: kbCard, matching: find.text('使用')),
          findsNothing,
          reason: '使用 must not appear while keyboard library refresh is running',
        );
        kbGate.complete();
        core.keyboardLibraryHold = null;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(
          find.descendant(of: kbCard, matching: find.text('使用')),
          findsOneWidget,
        );

        // Busy controller while pressing keyboard 使用 waits cleanly.
        final kbOpGate = Completer<void>();
        unawaited(app.run(() => kbOpGate.future));
        await tester.pump();
        final kbUseBtn = tester.widget<AppButton>(
          find.descendant(
            of: kbCard,
            matching: find.widgetWithText(AppButton, '使用'),
          ),
        );
        expect(kbUseBtn.onPress, isNull);
        final kbItem = core.keyboardSeeds.first.item;
        final pendingKbUse = MarketState.of(app).useItem(kbItem);
        await tester.pump();
        kbOpGate.complete();
        expect(await pendingKbUse, isTrue);
        await tester.pump(const Duration(seconds: 4));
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
}

class _OpaqueFailure {}

class _DelayedThemeMarketController extends MarketController {
  _DelayedThemeMarketController(
    super.platform,
    super.core, {
    required this.themeLibraryHold,
  });

  final Completer<void> themeLibraryHold;

  void setBusyThemeForTest(bool busy) {
    savingTheme = busy;
    notifyListeners();
  }

  @override
  Future<T> themeLibraryAction<T>(
    Future<T> Function() action, {
    bool refresh = false,
    bool libraryChanged = false,
    bool syncSchemeSettings = true,
    String? appliedThemeId,
  }) => super.themeLibraryAction(
    () async {
      if (libraryChanged && !refresh && !themeLibraryHold.isCompleted) {
        await themeLibraryHold.future;
      }
      return action();
    },
    refresh: refresh,
    libraryChanged: libraryChanged,
    syncSchemeSettings: syncSchemeSettings,
    appliedThemeId: appliedThemeId,
  );
}
