import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/market/market_detail.dart';
import 'package:keytao/src/ui/features/market/market_mine_page.dart';
import 'package:keytao/src/ui/features/market/market_page.dart';
import 'package:keytao/src/ui/features/market/market_share_page.dart';
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/skin/theme_background_preview.dart';
import 'package:keytao/src/ui/shell_frame.dart';

import '../market_fixture.dart';
import 'shots.dart';

final _root = (Directory('/tmp/keytao-shots')..createSync()).path;

void main() {
  final pictures = Link('$_root/theme-backgrounds');
  setUpAll(() {
    if (pictures.existsSync()) pictures.deleteSync();
    pictures.createSync(
      Directory('../crates/keytao-theme/backgrounds').absolute.path,
    );
  });
  group('browse', () => _shots(_browse));
  group('detail', () => _shots(_detail));
  group('states', () => _shots(_states));
  group('share', () => _shots(_share));
  group('mine', () => _shots(_mine));
  group('login', () => _shots(_login));
  group('blocked', () => _shots(_blocked));
  group('narrow-scale', () => _shots(_narrowScale));
  group('tab', () => _shots(_tab));
}

void _shots(Future<void> Function(_Market m) body) => shots((s) async {
  debugDefaultTargetPlatformOverride = s.phone
      ? TargetPlatform.iOS
      : TargetPlatform.macOS;
  await s.tester.pumpWidget(const SizedBox());
  await s.tester.runAsync(() async {
    final context = s.tester.element(find.byType(SizedBox));
    for (final id in themeBackgroundPresets.keys) {
      final image = themeBackgroundImage(_root, id)!;
      await precacheImage(image, context);
      if (context.mounted) {
        await precacheImage(ResizeImage(image, width: 320), context);
      }
    }
  });
  await body(_Market(s));
  debugDefaultTargetPlatformOverride = null;
});

class _Market {
  _Market(this.s);
  final Shots s;
  late MarketCore core;
  late MarketController app;

  WidgetTester get tester => s.tester;
  MarketState get state => MarketState.of(app);

  Future<MarketController> open({
    void Function(MarketCore core, MarketController app)? setUp,
    bool openBrowse = true,
  }) async {
    RustLib.dispose();
    core = MarketCore()..current = 'keytao.blank';
    RustLib.initMock(api: core);
    app = MarketController(s.platform, core, userRoot: _root);
    app.candidatePageSize = 5;
    core.account = const AccountUserDto(
      id: 7,
      nickname: '键友',
      email: 'user@example.invalid',
    );
    app.accountUser = core.account;
    core.seedInstalledTheme('t-01');
    final activeTheme = core.seedInstalledTheme('t-02', active: true);
    app.activeThemeId = activeTheme.id;
    core.marks['t-01'] = true;
    core.marks['t-02'] = false;
    core.seedInstalledKeyboard('k-01', app.keyboards);
    core.seedInstalledKeyboard('k-02', app.keyboards, active: true);
    core.marks['k-01'] = true;
    core.marks['k-02'] = false;
    app.keyboards = List.of(core.localKeyboards);
    setUp?.call(core, app);
    await s.open(app, page: openBrowse ? AppPage.market : AppPage.skin);
    if (openBrowse) {
      await s.settle();
      await s.settle();
    }
    return app;
  }
}

Future<void> _browse(_Market m) async {
  final s = m.s;
  await m.open();
  await s.shootFull('market');

  if (parity == null) {
    // Open sort menu to verify tick and menu placement
    await s.tap(find.byKey(const ValueKey('market-sort-button')));
    await s.settle();
    await s.shoot('market-sort-menu');
    // Close sort menu by re-selecting 下载最多
    await s.tap(find.text('下载最多').last);
    await s.settle();
  }

  // Switch to keyboards tab
  await s.tap(
    find.descendant(
      of: find.byKey(const ValueKey('market-kind-segmented')),
      matching: find.byKey(const ValueKey(MarketKindDto.keyboard)),
    ),
  );
  await s.settle();
  await s.shootFull('market-keyboards');
}

Future<void> _detail(_Market m) async {
  final s = m.s;
  await m.open();

  // Detail for theme t-03 (light toggle)
  final t3 = m.core.themeSeeds[2].item;
  unawaited(
    openMarketDetail(
      m.tester.element(find.byType(MarketPage)),
      m.app,
      t3,
      initialDark: false,
    ),
  );
  await s.settle();
  await s.settle();
  await s.shoot('market-detail-theme');

  // Toggle to dark preview
  await s.tap(find.byKey(const ValueKey(true)));
  await s.settle();
  await s.shoot('market-detail-theme-dark');

  if (parity == null) {
    // Detail for installed & liked theme t-01 (shows stats + 使用 + pink heart)
    Navigator.of(
      m.tester.element(find.byType(MarketPage, skipOffstage: false)),
    ).pop();
    await s.settle();
    final t1 = m.core.themeSeeds[0].item;
    unawaited(
      openMarketDetail(
        m.tester.element(find.byType(MarketPage)),
        m.app,
        t1,
        initialDark: false,
      ),
    );
    await s.settle();
    await s.settle();
    await s.shoot('market-detail-liked');
  }

  // Close detail and open keyboard detail for k-03
  Navigator.of(
    m.tester.element(find.byType(MarketPage, skipOffstage: false)),
  ).pop();
  await s.settle();
  final k3 = m.core.keyboardSeeds[2].item;
  unawaited(
    openMarketDetail(
      m.tester.element(find.byType(MarketPage)),
      m.app,
      k3,
    ),
  );
  await s.settle();
  await s.settle();
  await s.shoot('market-detail-keyboard');

  // Close detail and open 举报 dialog for t-03
  Navigator.of(
    m.tester.element(find.byType(MarketPage, skipOffstage: false)),
  ).pop();
  await s.settle();
  unawaited(
    showMarketReportDialog(
      m.tester.element(find.byType(MarketPage)),
      m.app,
      t3,
    ),
  );
  await s.settle();
  await s.shoot('market-report');
}

Future<void> _states(_Market m) async {
  final s = m.s;

  // Empty
  await m.open();
  m.state.debugSetState(items: const [], clearNextCursor: true, loading: false);
  await s.settle();
  await s.shootFull('market-empty');

  // No result
  m.state.debugSetState(
    query: '不存在的主题',
    items: const [],
    clearNextCursor: true,
    loading: false,
  );
  await s.settle();
  await s.shootFull('market-no-result');

  // Offline (3 items: t-01 使用, t-02 使用中, t-03 下载 disabled)
  m.state.debugSetState(
    query: '',
    items: [
      m.core.themeSeeds[0].item,
      m.core.themeSeeds[1].item,
      m.core.themeSeeds[2].item,
    ],
    clearNextCursor: true,
    offline: true,
    loading: false,
  );
  await s.settle();
  await s.shootFull('market-offline');

  // Loading (8 skeletons)
  m.state.debugSetState(
    items: const [],
    clearNextCursor: true,
    offline: false,
    loading: true,
  );
  await s.settle();
  await s.shootFull('market-loading');

  // Failed download on t-03
  final first12 = [for (final seed in m.core.themeSeeds.take(12)) seed.item];
  m.state.debugSetState(
    items: first12,
    nextCursor: '12',
    offline: false,
    loading: false,
    downloadErrors: const {'t-03': '下载失败'},
  );
  await s.settle();
  await s.shootFull('market-failed');

  // Needs app update: t-17 first followed by t-01..t-11
  final needsUpdateList = [
    m.core.themeSeeds[16].item,
    for (final seed in m.core.themeSeeds.take(11)) seed.item,
  ];
  m.state.debugSetState(
    items: needsUpdateList,
    nextCursor: '12',
    downloadErrors: const {},
    loading: false,
  );
  await s.settle();
  await s.shootFull('market-needs-update');
}

Future<void> _share(_Market m) async {
  final s = m.s;
  RustLib.dispose();
  final shareCore = MarketShareCore();
  RustLib.initMock(api: shareCore);
  final c = MarketShareController(s.platform, shareCore);
  c.activePage = AppPage.market;
  shareCore.addOwnKeyboard(c);

  await s.open(
    c,
    page: AppPage.market,
    home: ShellFrame(
      controller: c,
      child: MarketSharePage(controller: c),
    ),
  );
  await s.shootFull('market-share');

  await s.tap(find.byKey(const ValueKey('market-pick-theme-my.mist')));
  await s.shootFull('market-share-own-picture');
}

Future<void> _mine(_Market m) async {
  final s = m.s;
  RustLib.dispose();
  final shareCore = MarketShareCore();
  RustLib.initMock(api: shareCore);
  final c = MarketShareController(s.platform, shareCore);
  c.activePage = AppPage.market;
  shareCore.seedPrototypeMine(c);

  await s.open(
    c,
    page: AppPage.market,
    home: ShellFrame(
      controller: c,
      child: MarketMinePage(controller: c),
    ),
  );
  await s.shootFull('market-mine');
}

Future<void> _login(_Market m) async {
  final s = m.s;
  await m.open();
  await s.tap(
    find.descendant(
      of: find.byType(MarketPage),
      matching: find.text('分享'),
    ),
  );
  await s.settle();
  await s.shoot('market-login');
}

/// Captures the new 「已屏蔽的作者」 footer button and unblock dialog when
/// running with `SCREENSHOTS=1` (skipped by parity since the prototype has no
/// reference state for it).
Future<void> _blocked(_Market m) async {
  if (parity != null) return;
  final s = m.s;
  await m.open();
  m.state.debugSetState(
    blockedAuthors: const {'a-yan', 'a-bai'},
    authorNames: const {'a-yan': '砚台', 'a-bai': '白露未晞'},
  );
  await s.settle();
  await s.shootFull('market-blocked-button');

  await s.tap(find.byKey(const ValueKey('market-blocked-authors-button')));
  await s.settle();
  await s.shoot('market-blocked-dialog');
}

/// Captures `MarketDetailPage` keyboard stage at narrow widths and large text
/// scales (360 px @ 1.5x, 320 px @ 2.0x) when running with `SCREENSHOTS=1`.
Future<void> _narrowScale(_Market m) async {
  if (parity != null || !m.s.phone) return;
  final s = m.s;
  RustLib.dispose();
  final core = MarketCore()..current = 'keytao.blank';
  RustLib.initMock(api: core);
  final kbItem = core.keyboardSeeds.first.item;
  for (final (tag, width, scale) in const [
    ('360-15x', 360.0, 1.5),
    ('320-20x', 320.0, 2.0),
  ]) {
    s.tester.view.physicalSize = Size(width, 780);
    s.tester.platformDispatcher.textScaleFactorTestValue = scale;
    try {
      final app = MarketController(s.platform, core);
      app.activePage = AppPage.market;
      await s.open(
        app,
        page: AppPage.market,
        home: ShellFrame(
          controller: app,
          child: MarketDetailPage(controller: app, item: kbItem),
        ),
      );
      await s.settle();
      await s.shootFull('market-detail-keyboard-$tag');
    } finally {
      s.tester.platformDispatcher.clearTextScaleFactorTestValue();
      s.tester.view.physicalSize = const Size(390, 844);
    }
  }
}

/// Captures the 在线市场 navigation tab viewports (390/700/1200 light & dark,
/// plus 320 light at 100% and 200% text) for visual review against the
/// approved mockup.
Future<void> _tab(_Market m) async {
  if (parity != null) return;
  final s = m.s;
  await m.open();
  await s.shoot('market-tab');

  if (s.phone && s.brightness == Brightness.light) {
    for (final (name, scale) in const [
      ('320', 1.0),
      ('320-200pct', 2.0),
    ]) {
      try {
        await m.open();
        s.tester.view.physicalSize = const Size(320, 780);
        if (scale != 1.0) {
          s.tester.platformDispatcher.textScaleFactorTestValue = scale;
        }
        await s.settle();
        await s.shoot('market-tab-$name');
      } finally {
        s.tester.platformDispatcher.clearTextScaleFactorTestValue();
        s.tester.view.physicalSize = s.size;
      }
    }
  }
}
