import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/market/market_detail.dart';
import 'package:keytao/src/ui/features/market/market_page.dart';
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';

import 'market_fixture.dart';

const _themeItemId = 'theme_item_01';
const _keyboardItemId = 'kb_item_02_AB';
const _schemeItemId = 'scheme_item_03';
const _futureItemId = 'future_item_04';
const _blockedItemId = 'blocked_item_05';
const _minLengthId = 'Ab12_34-';
final _maxLengthId = 'aB09_-' * 10 + '1234'; // 64 chars

MarketCore _createMarketLinkCore() {
  final core = MarketCore();
  core.themeSeeds.insertAll(0, [
    MarketSeedItem(
      backingThemeId: 'keytao.peach',
      item: makeMarketTheme(
        id: _themeItemId,
        name: '青瓷深链主题',
        authorId: 'a-lin',
        authorName: '林晚',
        description: '通过网页链接打开的主题',
      ),
    ),
    MarketSeedItem(
      backingThemeId: 'keytao.peach',
      item: makeMarketTheme(
        id: _futureItemId,
        name: '未来格式主题',
        authorId: 'a-lin',
        authorName: '林晚',
        formatVersion: MarketState.maxThemeFormatVersion + 1,
      ),
    ),
    MarketSeedItem(
      backingThemeId: 'keytao.peach',
      item: makeMarketTheme(
        id: _blockedItemId,
        name: '被屏蔽作者主题',
        authorId: 'a-blocked',
        authorName: '屏蔽作者',
      ),
    ),
    MarketSeedItem(
      backingThemeId: 'keytao.peach',
      item: makeMarketTheme(
        id: _minLengthId,
        name: '最短ID主题',
        authorId: 'a-lin',
        authorName: '林晚',
      ),
    ),
    MarketSeedItem(
      backingThemeId: 'keytao.peach',
      item: makeMarketTheme(
        id: _maxLengthId,
        name: '最长ID主题',
        authorId: 'a-lin',
        authorName: '林晚',
      ),
    ),
  ]);
  core.keyboardSeeds.insert(
    0,
    MarketSeedItem(
      backingKeyboardId: 'keytao.keytao26',
      item: makeMarketKeyboard(
        id: _keyboardItemId,
        name: '深链双拼键盘',
        authorId: 'a-he',
        authorName: '河野',
        description: '通过网页链接打开的键盘',
      ),
    ),
  );
  core.schemeSeeds.insert(
    0,
    MarketSeedItem(
      item: makeMarketScheme(
        id: _schemeItemId,
        name: '深链音形方案',
        authorId: 'a-lin',
        authorName: '林晚',
        description: '通过网页链接打开的方案',
      ),
    ),
  );
  return core;
}

Future<({MarketController app, MarketCore core})> _pumpApp(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size size = const Size(1280, 900),
  MarketCore? core,
  AppPage initialPage = AppPage.input,
  OnboardingDto? initialOnboarding = const OnboardingDto(completed: true),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  RustLib.dispose();
  final marketCore = core ?? _createMarketLinkCore();
  RustLib.initMock(api: marketCore);
  addTearDown(RustLib.dispose);

  final app = MarketController(platform, marketCore)..activePage = initialPage;
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    app.dispose();
  });

  await tester.pumpWidget(
    KeyTaoApp(
      key: UniqueKey(),
      controller: app,
      initialOnboarding: initialOnboarding,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  return (app: app, core: marketCore);
}

void main() {
  testWidgets(
    'parses market links, ignores refused ids and invalid kinds, refuses unknown paths, and never logs the link',
    (tester) async {
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      final (:app, :core) = await _pumpApp(tester);

      // Unknown paths and non-keytao schemes are rejected.
      for (final rejected in [
        'keytao://ime/market/extra',
        'keytao://ime/MARKET?item=$_themeItemId',
        'keytao://other/market?item=$_themeItemId',
        'https://keytao.rea.ink/market?item=$_themeItemId',
      ]) {
        expect(app.handleLuaActionUrl(rejected), isFalse, reason: rejected);
      }

      // Refused item ids and invalid kinds still open the list without fetching an item.
      for (final refused in [
        'keytao://ime/market',
        'keytao://ime/market?kind=unknown',
        'keytao://ime/market?item=short77',
        'keytao://ime/market?item=${'x' * 65}',
        'keytao://ime/market?item=../secret12',
        'keytao://ime/market?item=bad%2Fslash',
        'keytao://ime/market?item=bad+space1',
        'keytao://ime/market?item=bad!char12',
        'keytao://ime/market?item=%ZZ1234567',
        'keytao://ime/market?item=',
      ]) {
        app.selectPage(AppPage.input);
        await tester.pump();
        expect(app.handleLuaActionUrl(refused), isTrue, reason: refused);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(app.activePage, AppPage.market, reason: refused);
        expect(core.getItemCalls, isEmpty, reason: refused);
        expect(find.byType(DialogPane), findsNothing, reason: refused);
        expect(find.byType(MarketDetailPage), findsNothing, reason: refused);
      }

      // Valid kind with refused item id switches the list tab and opens the list.
      expect(
        app.handleLuaActionUrl('keytao://ime/market?item=bad&kind=scheme'),
        isTrue,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(app.activePage, AppPage.market);
      expect(MarketState.of(app).kind, MarketKindDto.scheme);
      expect(core.getItemCalls, isEmpty);

      // Boundary valid item ids (8 and 64 chars) are accepted.
      for (final validId in [_minLengthId, _maxLengthId]) {
        expect(
          app.handleLuaActionUrl('keytao://ime/market?item=$validId'),
          isTrue,
          reason: validId,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(core.getItemCalls, contains(validId));
      }

      // Logs must never contain any link or item id.
      expect(
        logs.any(
          (line) =>
              line.contains('keytao://ime/market') ||
              line.contains(_themeItemId) ||
              line.contains(_minLengthId) ||
              line.contains(_maxLengthId) ||
              line.contains('secret12'),
        ),
        isFalse,
      );
    },
  );

  testWidgets(
    'item link opens detail dialog on wide window, selects its kind tab, and never installs or mutates anything',
    (tester) async {
      final (:app, :core) = await _pumpApp(tester);
      final initialTheme = app.activeThemeId;

      expect(
        app.handleLuaActionUrl(
          'keytao://ime/market?item=$_keyboardItemId&install=1&use=1&like=1',
        ),
        isTrue,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(app.activePage, AppPage.market);
      expect(MarketState.of(app).kind, MarketKindDto.keyboard);
      expect(core.getItemCalls, [_keyboardItemId]);
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text('深链双拼键盘'), findsWidgets);

      // Never installs, downloads, likes, or switches anything by itself.
      expect(core.installCalls, isEmpty);
      expect(core.installed, isEmpty);
      expect(core.downloadReportCalls, isEmpty);
      expect(core.likeCalls, isEmpty);
      expect(core.appliedKeyboards, isEmpty);
      expect(core.activatedSchemes, isEmpty);
      expect(app.activeThemeId, initialTheme);
    },
  );

  testWidgets(
    'item link opens detail sub-page on phone and opens newer-format items normally',
    (tester) async {
      final (:app, :core) = await _pumpApp(
        tester,
        platform: BridgePlatform.ios,
        size: const Size(390, 844),
      );

      expect(
        app.handleLuaActionUrl('keytao://ime/market?item=$_futureItemId'),
        isTrue,
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(app.activePage, AppPage.market);
      expect(core.getItemCalls, [_futureItemId]);
      expect(MarketState.of(app).kind, MarketKindDto.theme);
      expect(find.byType(MarketDetailPage), findsOneWidget);
      expect(find.byType(DialogPane), findsNothing);
      expect(
        find.descendant(
          of: find.byType(MarketDetailPage),
          matching: find.text('未来格式主题'),
        ),
        findsWidgets,
      );
      expect(
        find.descendant(
          of: find.byType(MarketDetailPage),
          matching: find.text('需要更新 App'),
        ),
        findsOneWidget,
      );
      expect(core.installCalls, isEmpty);

      // Backing out returns to the market list.
      Navigator.of(tester.element(find.byType(MarketDetailPage))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(MarketDetailPage), findsNothing);
      expect(find.byType(MarketPage), findsOneWidget);
    },
  );

  testWidgets('404, offline, and blocked author show toasts and no detail', (
    tester,
  ) async {
    final core = _createMarketLinkCore();
    core.blockedAuthors.add('a-blocked');
    final (:app, core: _) = await _pumpApp(tester, core: core);

    // 404 item -> toast 这个作品已下架.
    expect(
      app.handleLuaActionUrl('keytao://ime/market?item=missing_item_404'),
      isTrue,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(app.activePage, AppPage.market);
    expect(find.text('这个作品已下架'), findsOneWidget);
    expect(find.byType(DialogPane), findsNothing);

    // Blocked author (on first open) -> toast 已屏蔽该作者, not shown.
    expect(
      app.handleLuaActionUrl('keytao://ime/market?item=$_blockedItemId'),
      isTrue,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('已屏蔽该作者'), findsOneWidget);
    expect(find.byType(DialogPane), findsNothing);
    expect(find.text('被屏蔽作者主题'), findsNothing);

    // Offline -> existing market network error text as toast.
    core.offline = true;
    expect(
      app.handleLuaActionUrl('keytao://ime/market?item=$_themeItemId'),
      isTrue,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('网络不可用，请检查网络连接'), findsOneWidget);
    expect(find.byType(DialogPane), findsNothing);
  });

  testWidgets(
    'two quick links open only one detail for the last link, and same link twice never stacks dialogs',
    (tester) async {
      final core = _createMarketLinkCore();
      final firstGate = Completer<MarketItemDto>();
      final secondGate = Completer<MarketItemDto>();
      core.onGetItem = (id) {
        if (id == _themeItemId) return firstGate.future;
        if (id == _keyboardItemId) return secondGate.future;
        return Future.value(
          core.themeSeeds.firstWhere((s) => s.item.id == _minLengthId).item,
        );
      };

      final (:app, core: _) = await _pumpApp(tester, core: core);

      // Link 1 starts fetching, then link 2 arrives before link 1 finishes.
      expect(
        app.handleLuaActionUrl('keytao://ime/market?item=$_themeItemId'),
        isTrue,
      );
      await tester.pump();
      await tester.pump();
      expect(core.getItemCalls, [_themeItemId]);

      expect(
        app.handleLuaActionUrl('keytao://ime/market?item=$_keyboardItemId'),
        isTrue,
      );
      await tester.pump();
      await tester.pump();
      expect(core.getItemCalls, [_themeItemId, _keyboardItemId]);

      // Link 2 resolves first, then link 1 resolves late -> only link 2's detail is open.
      secondGate.complete(
        core.keyboardSeeds.firstWhere((s) => s.item.id == _keyboardItemId).item,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      firstGate.complete(
        core.themeSeeds.firstWhere((s) => s.item.id == _themeItemId).item,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(MarketState.of(app).kind, MarketKindDto.keyboard);
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text('深链双拼键盘'), findsWidgets);
      expect(find.text('青瓷深链主题'), findsNothing);

      // Sending the same link again while detail is open replaces cleanly (still one dialog).
      core.onGetItem = null;
      expect(
        app.handleLuaActionUrl('keytao://ime/market?item=$_keyboardItemId'),
        isTrue,
      );
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text('深链双拼键盘'), findsWidgets);

      // Open an unrelated sub-page, then send another item link -> closes sub-page and opens detail.
      Navigator.of(tester.element(find.byType(DialogPane))).pop();
      await tester.pumpAndSettle();
      openSubPage(
        tester.element(find.byType(AppShell)),
        app,
        (_) => const PageScaffold(title: 'Other', children: [Text('OtherSub')]),
      );
      await tester.pumpAndSettle();
      expect(find.text('OtherSub'), findsOneWidget);

      expect(
        app.handleLuaActionUrl('keytao://ime/market?item=$_themeItemId'),
        isTrue,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('OtherSub'), findsNothing);
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text('青瓷深链主题'), findsWidgets);
    },
  );

  testWidgets(
    'link received during setup guide waits until onboarding finishes',
    (tester) async {
      final (:app, :core) = await _pumpApp(
        tester,
        initialOnboarding: const OnboardingDto(completed: false),
      );
      expect(find.byType(OnboardingPage), findsOneWidget);

      expect(
        app.handleLuaActionUrl('keytao://ime/market?item=$_themeItemId'),
        isTrue,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(OnboardingPage), findsOneWidget);
      expect(core.getItemCalls, isEmpty);
      expect(find.byType(DialogPane), findsNothing);

      tester.widget<OnboardingPage>(find.byType(OnboardingPage)).onFinished();
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.byType(OnboardingPage), findsNothing);
      expect(app.activePage, AppPage.market);
      expect(core.getItemCalls, [_themeItemId]);
      expect(find.byType(DialogPane), findsOneWidget);
      expect(find.text('青瓷深链主题'), findsWidgets);
    },
  );

  testWidgets('cold start link queued before AppShell mounts opens item detail', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    RustLib.dispose();
    final core = _createMarketLinkCore();
    RustLib.initMock(api: core);
    addTearDown(RustLib.dispose);

    final app = MarketController(BridgePlatform.macOs, core)
      ..activePage = AppPage.input;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      app.dispose();
    });

    // Cold start: link arrives before AppShell mounts.
    expect(
      app.handleLuaActionUrl('keytao://ime/market?item=$_schemeItemId'),
      isTrue,
    );
    expect(core.getItemCalls, isEmpty);

    await tester.pumpWidget(
      KeyTaoApp(
        key: UniqueKey(),
        controller: app,
        initialOnboarding: const OnboardingDto(completed: true),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(app.activePage, AppPage.market);
    expect(MarketState.of(app).kind, MarketKindDto.scheme);
    expect(core.getItemCalls, [_schemeItemId]);
    expect(find.byType(MarketDetailPage), findsOneWidget);
    expect(core.installCalls, isEmpty);
  });
}
