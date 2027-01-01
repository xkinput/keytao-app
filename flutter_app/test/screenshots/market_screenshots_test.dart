import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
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
  group('schemes', () => _shots(_schemes));
  group('repair3', () => _shots(_repair3));
  group('own-pictures', () => _shots(_ownPictures));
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
      for (final (width, height) in const [
        (320, 240),
        (480, 240),
        (480, 320),
        (640, 240),
        (640, 320),
      ]) {
        if (context.mounted) {
          await precacheImage(
            CoverResizeImage(image, minWidth: width, minHeight: height),
            context,
          );
        }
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

/// Captures scheme list, detail, share (normal, too large, no package),
/// library menu at 390, 700, 1200 (light & dark), plus 320 px @ 200% text.
Future<void> _schemes(_Market m) async {
  if (parity != null) return;
  final s = m.s;

  // 1. Scheme list & detail (configure 26 键 recommending wubi86 via App rule).
  await m.open(
    setUp: (core, app) {
      final base = app.keyboards.first;
      final wubiKb = KeyboardSummaryDto(
        id: 'keytao.qwerty26',
        name: '26 键',
        description: '',
        builtIn: true,
        current: false,
        hasMnemonics: false,
        recommendedSchemas: const ['wubi86'],
        previewLayoutJson: base.previewLayoutJson,
      );
      app.keyboards = [...app.keyboards, wubiKb];
      core.localKeyboards.add(wubiKb);
    },
  );
  await s.tap(
    find.descendant(
      of: find.byKey(const ValueKey('market-kind-segmented')),
      matching: find.byKey(const ValueKey(MarketKindDto.scheme)),
    ),
  );
  await s.settle();
  await s.shootFull('market-schemes-list');

  // 2. Scheme detail (五笔 86 大词库).
  await s.tap(find.byKey(const ValueKey('market-card-open-s-01')));
  await s.settle();
  await s.settle();
  await s.shootFull('market-schemes-detail');

  // 3. Share page (normal).
  RustLib.dispose();
  final shareCore = MarketShareCore();
  RustLib.initMock(api: shareCore);
  final shareApp = MarketShareController(s.platform, shareCore);
  shareApp.activePage = AppPage.market;
  await s.open(
    shareApp,
    page: AppPage.market,
    home: ShellFrame(
      controller: shareApp,
      child: MarketSharePage(
        controller: shareApp,
        kind: MarketKindDto.scheme,
      ),
    ),
  );
  await s.settle();
  await s.shootFull('market-schemes-share');

  // 4. Share page (too large).
  RustLib.dispose();
  final largeCore = MarketShareCore();
  largeCore.schemeSharePreviews['local-wubi86-plus'] =
      MarketSchemeSharePreviewDto(
        schemeKey: 'local-wubi86-plus',
        defaultName: '五笔 86 大词库',
        defaultSource: 'https://github.com/linjiansong/wubi86-plus',
        info: prototypeSchemeSeeds().first.schemeInfo!,
        archiveBytes: BigInt.from(35 * 1024 * 1024 + 419430),
        maxArchiveBytes: BigInt.from(30 * 1024 * 1024),
        sha256: marketHash('oversize-shot'),
      );
  RustLib.initMock(api: largeCore);
  final largeApp = MarketShareController(s.platform, largeCore);
  largeApp.activePage = AppPage.market;
  await s.open(
    largeApp,
    page: AppPage.market,
    home: ShellFrame(
      controller: largeApp,
      child: MarketSharePage(
        controller: largeApp,
        kind: MarketKindDto.scheme,
      ),
    ),
  );
  await s.settle();
  await s.shootFull('market-schemes-share-too-large');

  // 5. Share page (no shareable package).
  RustLib.dispose();
  final emptyCore = MarketShareCore(withOwnItems: false);
  RustLib.initMock(api: emptyCore);
  final emptyApp = MarketShareController(s.platform, emptyCore);
  emptyApp.activePage = AppPage.market;
  await s.open(
    emptyApp,
    page: AppPage.market,
    home: ShellFrame(
      controller: emptyApp,
      child: MarketSharePage(
        controller: emptyApp,
        kind: MarketKindDto.scheme,
      ),
    ),
  );
  await s.settle();
  await s.shootFull('market-schemes-share-empty');

  // 6. Library menu for a shareable scheme (PC menu & phone sheet).
  RustLib.dispose();
  final libCore = MarketShareCore();
  RustLib.initMock(api: libCore);
  final libApp = MarketShareController(s.platform, libCore);
  libApp.installedPackages = [
    ...libApp.installedPackages,
    const InstalledPackageDto(
      schemeKey: 'local-wubi86-plus',
      version: '3.2',
      active: false,
      inUse: false,
      hasPackageZip: true,
      source: 'local',
      displayName: '五笔 86 大词库',
    ),
  ];
  await s.open(libApp, page: AppPage.input);
  await s.settle();
  final libCard = find.byKey(const ValueKey('shelf-scheme-local-wubi86-plus'));
  await s.tester.ensureVisible(libCard);
  await s.settle();
  if (s.phone) {
    await s.tap(libCard);
  } else {
    await s.tap(
      find.descendant(of: libCard, matching: find.byIcon(AppIcons.dots)),
    );
  }
  await s.settle();
  await s.shoot('market-schemes-library-menu');

  // 7. 320 px and 200% text scale checks (light phone).
  if (s.phone && s.brightness == Brightness.light) {
    try {
      await m.open(
        setUp: (core, app) {
          final base = app.keyboards.first;
          final wubiKb = KeyboardSummaryDto(
            id: 'keytao.qwerty26',
            name: '26 键',
            description: '',
            builtIn: true,
            current: false,
            hasMnemonics: false,
            recommendedSchemas: const ['wubi86'],
            previewLayoutJson: base.previewLayoutJson,
          );
          app.keyboards = [...app.keyboards, wubiKb];
          core.localKeyboards.add(wubiKb);
        },
      );
      s.tester.view.physicalSize = const Size(320, 780);
      s.tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      await s.settle();
      await s.shoot('market-tab-320-200pct');

      await s.tap(
        find.descendant(
          of: find.byKey(const ValueKey('market-kind-segmented')),
          matching: find.byKey(const ValueKey(MarketKindDto.scheme)),
        ),
      );
      await s.settle();
      await s.shoot('market-schemes-list-320-200pct');

      await s.tap(find.byKey(const ValueKey('market-card-open-s-01')));
      await s.settle();
      await s.settle();
      await s.shoot('market-schemes-detail-320-200pct');
    } finally {
      s.tester.platformDispatcher.clearTextScaleFactorTestValue();
      s.tester.view.physicalSize = s.size;
    }

    try {
      RustLib.dispose();
      final narrowShareCore = MarketShareCore();
      RustLib.initMock(api: narrowShareCore);
      final narrowShareApp = MarketShareController(s.platform, narrowShareCore);
      narrowShareApp.activePage = AppPage.market;
      s.tester.view.physicalSize = const Size(320, 780);
      s.tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      await s.open(
        narrowShareApp,
        page: AppPage.market,
        home: ShellFrame(
          controller: narrowShareApp,
          child: MarketSharePage(
            controller: narrowShareApp,
            kind: MarketKindDto.scheme,
          ),
        ),
      );
      await s.settle();
      await s.shoot('market-schemes-share-320-200pct');
    } finally {
      s.tester.platformDispatcher.clearTextScaleFactorTestValue();
      s.tester.view.physicalSize = s.size;
    }
  }
}

/// Captures repair-3 states at 390 and 1280:
/// - scheme share page with upload running
/// - scheme share page with stop-upload confirmation dialog
/// - scheme detail page offline with warning notice and 重试 button
Future<void> _repair3(_Market m) async {
  if (parity != null) return;
  final s = m.s;
  // Only capture 390 (phone) and 1280 (desktop) as requested.
  if (s.device == 'medium-700') return;
  final targetSize = s.phone ? const Size(390, 844) : const Size(1280, 820);
  s.tester.view.physicalSize = targetSize;
  try {
    // 1. Share page (upload running) & 2. Stop confirmation dialog.
    RustLib.dispose();
    final shareCore = MarketShareCore();
    final uploadHold = Completer<void>();
    shareCore.shareHold = uploadHold;
    RustLib.initMock(api: shareCore);
    final shareApp = MarketShareController(s.platform, shareCore);
    shareApp.activePage = AppPage.market;
    await s.open(
      shareApp,
      page: AppPage.market,
      home: ShellFrame(
        controller: shareApp,
        child: MarketSharePage(
          controller: shareApp,
          kind: MarketKindDto.scheme,
          localId: 'local-zrm-git',
        ),
      ),
    );
    s.tester.view.physicalSize = targetSize;
    await s.settle();

    final submitBtn = find.byKey(const ValueKey('market-share-submit'));
    await s.tester.ensureVisible(submitBtn);
    await s.tester.tap(submitBtn);
    await s.tester.pump();

    shareApp.cloudTransferProgress = CloudTransferProgressDto(
      direction: 'upload',
      schemeKey: 'local-zrm-git',
      bytesTransferred: BigInt.from(4456448),
      totalBytes: BigInt.from(8912896),
    );
    shareApp.notifyListeners();
    await s.tester.pump(const Duration(milliseconds: 100));
    await s.shoot('market-share-uploading');

    // Trigger Back while uploading -> stop question dialog.
    await s.tester.tap(find.byIcon(AppIcons.arrowLeft));
    await s.settle();
    await s.shoot('market-share-stop-confirm');

    // Cancel cleanly before teardown.
    await s.tester.tap(find.text('停止'));
    await s.settle();

    // 3. Offline scheme detail page.
    await m.open();
    s.tester.view.physicalSize = targetSize;
    await s.settle();
    await s.tap(
      find.descendant(
        of: find.byKey(const ValueKey('market-kind-segmented')),
        matching: find.byKey(const ValueKey(MarketKindDto.scheme)),
      ),
    );
    await s.settle();
    m.core.offline = true;
    await s.tap(find.byKey(const ValueKey('market-card-open-s-01')));
    await s.settle();
    await s.shoot('market-scheme-detail-offline');
  } finally {
    s.tester.view.physicalSize = s.size;
  }
}

Future<void> _ownPictures(_Market m) async {
  final s = m.s;
  final isPhone = s.device == 'phone-390';
  final isDesktopLight =
      s.device == 'desktop-1200' && s.brightness == Brightness.light;
  if (!isPhone && !isDesktopLight) return;

  final targetSize = isDesktopLight ? const Size(1280, 820) : s.size;
  final previewCache = Directory.systemTemp.createTempSync(
    'keytao-mkt-pic-shots-',
  );
  addTearDown(() => previewCache.deleteSync(recursive: true));

  final dayPanelId = 'custom-${'1' * 64}';
  final dayKbId = 'custom-${'2' * 64}';
  final nightPanelId = 'custom-${'3' * 64}';
  final nightKbId = 'custom-${'4' * 64}';
  final mapFiles = {
    dayPanelId: '../crates/keytao-theme/backgrounds/sky-day-panel.jpg',
    dayKbId: '../crates/keytao-theme/backgrounds/sky-day.jpg',
    nightPanelId: '../crates/keytao-theme/backgrounds/ridge-night-panel.jpg',
    nightKbId: '../crates/keytao-theme/backgrounds/ridge-night.jpg',
  };
  for (final entry in mapFiles.entries) {
    File(entry.value).copySync('${previewCache.path}/${entry.key}.jpg');
  }

  await s.tester.runAsync(() async {
    final context = s.tester.element(find.byType(SizedBox));
    for (final id in mapFiles.keys) {
      final image = themeBackgroundImage(
        null,
        id,
        fallbackDirs: [previewCache.path],
      )!;
      await precacheImage(image, context);
      for (final (width, height) in const [
        (320, 240),
        (480, 240),
        (480, 320),
        (640, 240),
        (640, 320),
      ]) {
        if (context.mounted) {
          await precacheImage(
            CoverResizeImage(image, minWidth: width, minHeight: height),
            context,
          );
        }
      }
    }
  });

  final picItem = MarketItemDto(
    id: 't-own-pic',
    kind: MarketKindDto.theme,
    name: '晴空远山',
    description: '带自定义壁纸的昼夜主题',
    author: const MarketAuthorDto(id: 'a-pic', name: '林间松'),
    formatVersion: 3,
    contentHash: 'a'.padRight(64, '1'),
    contentBytes: BigInt.from(1840),
    publishedAt: '2027-01-02T00:00:00Z',
    downloadCount: 326,
    likeCount: 84,
    pictures: [
      for (final id in mapFiles.keys)
        MarketPictureDto(
          id: id,
          url: 'https://dl.keytao.rea.ink/market/pictures/$id.jpg',
          previewUrl: 'https://dl.keytao.rea.ink/market/pictures/$id-480.jpg',
          bytes: BigInt.from(65536),
          width: 1200,
          height: 800,
        ),
    ],
  );
  final plainItem = MarketItemDto(
    id: 't-plain',
    kind: MarketKindDto.theme,
    name: '青瓷素纸',
    description: '纯色主题',
    author: const MarketAuthorDto(id: 'a-plain', name: '素墨'),
    formatVersion: 3,
    contentHash: 'b'.padRight(64, '2'),
    contentBytes: BigInt.from(920),
    publishedAt: '2027-01-02T00:00:00Z',
    downloadCount: 192,
    likeCount: 41,
  );

  s.tester.view.physicalSize = targetSize;
  try {
    RustLib.dispose();
    final core = MarketCore(
      themeSeeds: [
        MarketSeedItem(item: picItem, backingThemeId: 'keytao.sky'),
        MarketSeedItem(item: plainItem, backingThemeId: 'keytao.peach'),
      ],
    );
    core.onLoad = (item) async {
      final backing = core.find(
        item.id == picItem.id ? 'keytao.sky' : 'keytao.peach',
      );
      Map<String, dynamic> buildLook(Map<String, dynamic> raw, bool dark) {
        final copy = jsonDecode(jsonEncode(raw)) as Map<String, dynamic>;
        final font = copy['font'];
        if (font is Map && font['effectiveFamily'] == null) {
          font['effectiveFamily'] = 'packages/forui/Inter';
        }
        if (item.id == picItem.id) {
          (copy['panel'] as Map)['backgroundImage'] =
              dark ? nightPanelId : dayPanelId;
          ((copy['mobile'] as Map)['keyboard'] as Map)['backgroundImage'] =
              dark ? nightKbId : dayKbId;
        }
        return copy;
      }

      return MarketLoadedItemDto(
        kind: MarketKindDto.theme,
        contentHash: item.contentHash,
        fromCache: false,
        lightPreviewJson: jsonEncode(buildLook(backing.looks['light'], false)),
        darkPreviewJson: jsonEncode(buildLook(backing.looks['dark'], true)),
        pictureCacheDir: item.id == picItem.id ? previewCache.path : null,
      );
    };
    core.onLoadPictures = (item, full) async => MarketLoadedPicturesDto(
      dir: item.id == picItem.id ? previewCache.path : '',
      changed: false,
    );
    RustLib.initMock(api: core);
    final app = MarketController(s.platform, core, userRoot: _root);
    app.candidatePageSize = 5;
    await s.open(app, page: AppPage.market);
    s.tester.view.physicalSize = targetSize;
    await s.settle();
    await s.settle();
    await s.shoot(isDesktopLight ? '1280-market-pictures' : 'market-pictures');
  } finally {
    s.tester.view.physicalSize = s.size;
  }
}
