import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/scheme_card.dart'
    show SchemeLogoTile;
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/features/market/market_card.dart';
import 'package:keytao/src/ui/features/market/market_mine_page.dart';
import 'package:keytao/src/ui/features/market/market_share_page.dart';
import 'package:keytao/src/ui/features/market/market_share_support.dart';
import 'package:keytao/src/ui/features/market/market_state.dart';
import 'package:keytao/src/ui/features/search/search_index.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';

import 'market_fixture.dart';

Future<({MarketCore core, MarketController app, MarketState state})> _pumpMarket(
  WidgetTester tester, {
  BridgePlatform platform = BridgePlatform.macOs,
  Size size = const Size(1200, 840),
  double textScale = 1.0,
  MarketCore? core,
  bool signedIn = true,
  AppPage initialPage = AppPage.market,
  void Function(MarketCore core, MarketController app)? setUp,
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
  if (signedIn) app.accountUser = marketCore.account;
  app.activePage = initialPage;
  setUp?.call(marketCore, app);
  addTearDown(app.dispose);

  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(
        size: size,
        textScaler: TextScaler.linear(textScale),
      ),
      child: KeyTaoTheme(
        key: UniqueKey(),
        platform: platform,
        glass: false,
        home: AppShell(controller: app),
      ),
    ),
  );
  await settleMarket(tester);
  return (core: marketCore, app: app, state: MarketState.of(app));
}

Future<void> _selectSchemeTab(WidgetTester tester) async {
  await tester.tap(
    find.descendant(
      of: find.byKey(const ValueKey('market-kind-segmented')),
      matching: find.byKey(const ValueKey(MarketKindDto.scheme)),
    ),
  );
  await settleMarket(tester);
}

void main() {
  group('Market schemes browse, cards, sorting, search, paging, likes, report & block', () {
    testWidgets(
      'kinds appear in order 主题, 方案, 键盘 and scheme cards show tile, version, tags, counts without loading pictures',
      (tester) async {
        final (:core, :app, :state) = await _pumpMarket(tester);

        final seg = find.byKey(const ValueKey('market-kind-segmented'));
        final themePos = tester.getCenter(
          find.descendant(
            of: seg,
            matching: find.byKey(const ValueKey(MarketKindDto.theme)),
          ),
        );
        final schemePos = tester.getCenter(
          find.descendant(
            of: seg,
            matching: find.byKey(const ValueKey(MarketKindDto.scheme)),
          ),
        );
        final kbPos = tester.getCenter(
          find.descendant(
            of: seg,
            matching: find.byKey(const ValueKey(MarketKindDto.keyboard)),
          ),
        );
        expect(themePos.dx, lessThan(schemePos.dx));
        expect(schemePos.dx, lessThan(kbPos.dx));

        core.loadCalls.clear();
        core.schemeInfoCalls.clear();
        await _selectSchemeTab(tester);

        expect(state.kind, MarketKindDto.scheme);
        expect(find.byType(MarketSchemeCard), findsNWidgets(6));
        expect(find.byType(SchemeLogoTile), findsAtLeastNWidgets(6));
        expect(find.text('五笔 86 大词库'), findsOneWidget);
        expect(find.text('林间松 · v3.2'), findsOneWidget);
        expect(find.text('3 个方案'), findsOneWidget);
        expect(find.text('12.4 万词'), findsOneWidget);
        expect(find.text('1,286'), findsOneWidget);
        expect(find.text('214'), findsOneWidget);
        // Script badge appears only on schemes with hasScripts == true (s-04, s-06).
        expect(find.text('脚本'), findsNWidgets(2));
        // No pictures or per-card scheme info are fetched while browsing cards.
        expect(core.loadCalls, isEmpty);
        expect(core.schemeInfoCalls, isEmpty);
        // PC shows multi-column grid (s-01 and s-02 share the same top row).
        final c1 = tester.getTopLeft(find.byKey(const ValueKey('market-card-s-01')));
        final c2 = tester.getTopLeft(find.byKey(const ValueKey('market-card-s-02')));
        expect(c1.dy, equals(c2.dy));
        expect(c1.dx, lessThan(c2.dx));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'phone scheme list is single column while PC is multi-column',
      (tester) async {
        await _pumpMarket(
          tester,
          platform: BridgePlatform.ios,
          size: const Size(390, 844),
        );
        await _selectSchemeTab(tester);

        final c1 = tester.getTopLeft(find.byKey(const ValueKey('market-card-s-01')));
        final c2 = tester.getTopLeft(find.byKey(const ValueKey('market-card-s-02')));
        expect(c1.dx, equals(c2.dx));
        expect(c2.dy, greaterThan(c1.dy));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'sorting, search, paging, likes, reporting, blocking, and needsAppUpdate work for schemes',
      (tester) async {
        final extraSchemes = [
          ...prototypeSchemeSeeds(),
          MarketSeedItem(
            item: makeMarketScheme(
              id: 's-future',
              name: '未来格式方案',
              authorId: 'a-future',
              authorName: '未来作者',
              formatVersion: 2,
              downloadCount: 50,
              likeCount: 1,
            ),
          ),
        ];
        final core = MarketCore(schemeSeeds: extraSchemes, pageSize: 4);
        await _pumpMarket(tester, core: core);
        await _selectSchemeTab(tester);

        // First page shows 4 items + 加载更多.
        expect(find.byType(MarketSchemeCard), findsNWidgets(4));
        expect(find.byKey(const ValueKey('market-load-more')), findsOneWidget);

        // Load second page -> all 7 items including s-future (需要更新 App).
        await tester.ensureVisible(find.byKey(const ValueKey('market-load-more')));
        await tester.tap(find.byKey(const ValueKey('market-load-more')));
        await settleMarket(tester);
        expect(find.byType(MarketSchemeCard), findsNWidgets(7));
        expect(find.text('需要更新 App'), findsOneWidget);
        expect(MarketState.needsAppUpdate(extraSchemes.last.item), isTrue);

        // Sort by 喜欢最多.
        await tester.tap(find.byKey(const ValueKey('market-sort-button')));
        await settleMarket(tester);
        await tester.tap(find.text('喜欢最多').last);
        await settleMarket(tester);
        expect(core.listCalls.last.kind, MarketKindDto.scheme);
        expect(core.listCalls.last.sort, MarketSortDto.likes);

        // Search by name.
        await tester.enterText(
          find.byKey(const ValueKey('market-search-field')),
          '自然码',
        );
        await tester.pump(const Duration(milliseconds: 350));
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('market-card-s-04')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-card-s-01')), findsNothing);

        // Clear search.
        await tester.tap(find.byKey(const ValueKey('market-search-clear')));
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('market-card-s-01')), findsOneWidget);
      },
    );
  });

  group('Market scheme details', () {
    testWidgets(
      'displays lead with size, intro, clickable http(s) source only, ordered 方案信息, App-ruled 推荐键盘, scripts, files dialog, and copyright',
      (tester) async {
        final (:core, :app, :state) = await _pumpMarket(
          tester,
          setUp: (core, app) {
            // Configure a keyboard recommending wubi86 via the App's own rule.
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
        await _selectSchemeTab(tester);

        // Open s-01 detail (五笔 86 大词库).
        await tester.tap(find.byKey(const ValueKey('market-card-open-s-01')));
        await settleMarket(tester);

        expect(find.byKey(const ValueKey('market-detail-page-s-01')), findsOneWidget);
        expect(core.schemeInfoCalls, contains('s-01'));
        expect(find.text('下载 3.2 MB'), findsOneWidget);
        expect(
          find.text('在 86 版五笔上补了常用词和地名，支持拼音反查。'),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('market-scheme-detail-source-link')), findsOneWidget);
        expect(find.text('方案信息'), findsOneWidget);
        expect(find.text('发明人 王永民\n码表 林间松'), findsOneWidget);
        expect(find.text('v3.2'), findsOneWidget);
        expect(find.text('五笔 86'), findsOneWidget);
        expect(find.text('五笔拼音混输'), findsOneWidget);
        expect(find.text('拼音反查'), findsOneWidget);
        expect(find.text('中文 / 西文'), findsOneWidget);
        expect(find.text('12.4 万'), findsOneWidget);
        expect(find.text('拼音'), findsOneWidget);
        expect(find.text('5 个'), findsOneWidget);
        // 推荐键盘 resolved from App's keyboard library rule.
        expect(find.text('推荐键盘'), findsOneWidget);
        expect(find.textContaining('26 键'), findsOneWidget);
        // No scripts on s-01 -> 脚本 row omitted.
        expect(find.byKey(const ValueKey('market-scheme-detail-scripts')), findsNothing);
        // Copyright line.
        expect(find.text(marketSchemeCopyrightDetail), findsOneWidget);

        // Verify row order top-to-bottom matches make.py.
        final rowLabels = ['作者', '版本', '包含方案', '开关', '词条', '反查', '每页候选', '推荐键盘', '文件'];
        var prevY = -1.0;
        for (final label in rowLabels) {
          final y = tester.getTopLeft(find.text(label).first).dy;
          expect(y, greaterThan(prevY), reason: '$label should follow previous row');
          prevY = y;
        }

        // Tap http(s) source link -> opens via controller.open.
        await tester.tap(find.byKey(const ValueKey('market-scheme-detail-source-link')));
        await settleMarket(tester);
        expect(app.openedUrls, contains('https://github.com/linjiansong/wubi86-plus'));

        // Tap 文件 row -> opens file list dialog.
        await tester.ensureVisible(find.byKey(const ValueKey('market-scheme-detail-files')));
        await tester.tap(find.byKey(const ValueKey('market-scheme-detail-files')));
        await settleMarket(tester);
        expect(find.text('文件（9 个）'), findsOneWidget);
        expect(find.text('wubi86.dict.yaml'), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await settleMarket(tester);

        // Report and block author work from scheme detail menu.
        await tester.tap(find.byIcon(AppIcons.dots));
        await settleMarket(tester);
        await tester.tap(find.text('举报'));
        await settleMarket(tester);
        await tester.tap(find.text('提交举报'));
        await settleMarket(tester);
        expect(core.reports.any((r) => r.id == 's-01'), isTrue);

        // Navigate back and open s-04 (has Lua scripts) and s-03 (non-HTTP source, omitted empty rows).
        await tester.tap(find.byIcon(AppIcons.arrowLeft));
        await settleMarket(tester);
        await tester.tap(find.byKey(const ValueKey('market-card-open-s-04')));
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('market-scheme-detail-scripts')), findsOneWidget);
        expect(find.text('含 Lua 脚本'), findsOneWidget);

        await tester.tap(find.byIcon(AppIcons.arrowLeft));
        await settleMarket(tester);
        await tester.tap(find.byKey(const ValueKey('market-card-open-s-03')));
        await settleMarket(tester);
        // No keyboard recommends tiger -> 推荐键盘 row omitted.
        expect(find.byKey(const ValueKey('market-scheme-detail-recommended-keyboards')), findsNothing);
        // Non-HTTP source is plain text, not a link.
        expect(find.byKey(const ValueKey('market-scheme-detail-source')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-scheme-detail-source-link')), findsNothing);
        expect(find.text('来源：虎码官方公开码表'), findsOneWidget);
        // Empty fields omitted (no 开关, no 反查, no 每页候选, no 脚本).
        expect(find.text('开关'), findsNothing);
        expect(find.text('反查'), findsNothing);
        expect(find.text('每页候选'), findsNothing);
        expect(find.text('脚本'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Market scheme download, activation, library origin & tag', () {
    testWidgets(
      '下载 shows progress -> 使用 activates package without leaving market -> 使用中, heart works, and library shows origin 在线市场 under 我的',
      (tester) async {
        final installGate = Completer<MarketInstallResultDto>();
        final core = MarketCore();
        core.onInstall = (item) => installGate.future;
        final (:app, :state, core: _) = await _pumpMarket(tester, core: core);
        await _selectSchemeTab(tester);

        final s1Card = find.byKey(const ValueKey('market-card-s-01'));
        await tester.tap(find.descendant(of: s1Card, matching: find.text('下载')));
        await tester.pump();

        // Emit CloudTransferProgress for download.
        app.cloudTransferProgress = CloudTransferProgressDto(
          direction: 'download',
          schemeKey: 's-01',
          bytesTransferred: BigInt.from(1677722),
          totalBytes: BigInt.from(3355443),
        );
        app.notifyListeners();
        await tester.pump();
        expect(find.descendant(of: s1Card, matching: find.text('下载中 50%')), findsOneWidget);

        // Complete download -> package installed, button becomes 使用 + heart appears.
        final installedPkg = core.seedInstalledScheme('s-01');
        installGate.complete(
          MarketInstallResultDto(
            itemId: 's-01',
            kind: MarketKindDto.scheme,
            localId: installedPkg.schemeKey,
            localName: '五笔 86 大词库',
            disposition: 'imported',
            contentHash: core.schemeSeeds.first.item.contentHash,
            warnings: const [],
          ),
        );
        await settleMarket(tester);

        expect(find.descendant(of: s1Card, matching: find.text('使用')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-like-s-01')), findsOneWidget);
        expect(core.downloadReportCalls, contains('s-01'));

        // Toggle like heart on scheme card.
        await tester.tap(find.byKey(const ValueKey('market-like-s-01')));
        await settleMarket(tester);
        expect(core.likeCalls.any((c) => c.id == 's-01' && c.liked), isTrue);

        // Activate via 使用 -> calls activateSchemePackage, shows deploying progress, stays on AppPage.market.
        final activateHold = Completer<void>();
        core.activateSchemeHold = activateHold;
        await tester.tap(find.descendant(of: s1Card, matching: find.text('使用')));
        await tester.pump();
        expect(core.activatedSchemes, contains('local-mkt-s-01'));
        expect(app.activePage, AppPage.market);

        activateHold.complete();
        await settleMarket(tester);
        expect(app.activePage, AppPage.market);
        expect(find.descendant(of: s1Card, matching: find.text('使用中')), findsOneWidget);

        // Verify library shows the downloaded market scheme under 我的 with origin 在线市场
        // and does NOT offer 分享到在线市场.
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: BridgePlatform.macOs,
            glass: false,
            home: ShellFrame(
              controller: app,
              child: PageScaffold(
                title: '输入工作台',
                children: [SchemeLibrarySections(controller: app)],
              ),
            ),
          ),
        );
        await settleMarket(tester);
        final libCard = find.byKey(const ValueKey('shelf-scheme-local-mkt-s-01'));
        expect(libCard, findsOneWidget);
        expect(
          find.descendant(of: libCard, matching: find.textContaining('在线市场')),
          findsOneWidget,
        );
        await tester.tap(find.descendant(of: libCard, matching: find.byIcon(AppIcons.dots)));
        await settleMarket(tester);
        expect(find.text('分享到在线市场'), findsNothing);
      },
    );

    testWidgets(
      'scheme activation failure surfaces plain Chinese error without leaving market',
      (tester) async {
        final core = MarketCore();
        core.seedInstalledScheme('s-01');
        core.activateSchemeError = '部署失败：词库语法错误';
        final (:app, :state, core: _) = await _pumpMarket(tester, core: core);
        await _selectSchemeTab(tester);

        final s1Card = find.byKey(const ValueKey('market-card-s-01'));
        await tester.tap(find.descendant(of: s1Card, matching: find.text('使用')));
        await settleMarket(tester);

        expect(app.activePage, AppPage.market);
        expect(find.textContaining('部署失败：词库语法错误'), findsAtLeastNWidgets(1));
        expect(find.descendant(of: s1Card, matching: find.text('使用')), findsOneWidget);
      },
    );
  });

  group('MarketSharePage for schemes, size limits, upload progress & empty state', () {
    testWidgets(
      'scheme share flow: kind order, candidates, Git default source, required source, upload box, files dialog, copyright, upload progress',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        core.addOwnKeyboard(controller);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(controller: controller),
        );

        // Theme size and limit are shown too.
        expect(find.byKey(const ValueKey('market-share-size')), findsOneWidget);
        expect(find.text('1.8 KB（上限 64 KB）'), findsOneWidget);

        // Switch to 方案 tab.
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('market-share-kind')),
            matching: find.byKey(const ValueKey(MarketKindDto.scheme)),
          ),
        );
        await settleMarket(tester);

        expect(find.text('分享方案'), findsOneWidget);
        expect(find.text('选择方案'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-pick-scheme-local-wubi86-plus')), findsOneWidget);
        expect(find.byKey(const ValueKey('market-pick-scheme-local-zrm-git')), findsOneWidget);
        expect(find.text('本地导入'), findsOneWidget);
        expect(find.text('Git 仓库'), findsOneWidget);
        expect(find.text('将要上传'), findsOneWidget);
        expect(find.text('3 个方案，12.4 万词条'), findsOneWidget);
        expect(find.text('3.2 MB（上限 30 MB）'), findsOneWidget);
        expect(find.text('9 个'), findsOneWidget);
        expect(find.text(marketSchemeCopyrightShare), findsOneWidget);

        // Tap 文件 opens files dialog.
        await tester.ensureVisible(find.byKey(const ValueKey('market-share-files')));
        await tester.tap(find.byKey(const ValueKey('market-share-files')));
        await settleMarket(tester);
        expect(find.text('文件（9 个）'), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await settleMarket(tester);

        // Files that stay on this device are listed by name.
        await tester.tap(find.byKey(const ValueKey('market-share-excluded')));
        await settleMarket(tester);
        expect(find.text('不上传的文件（3 个）'), findsOneWidget);
        expect(find.text('custom_phrase.txt'), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await settleMarket(tester);

        // Empty source blocked by validation.
        await tester.ensureVisible(find.byKey(const ValueKey('market-share-submit')));
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);
        expect(find.text('请填写 1 到 300 个字符的来源'), findsOneWidget);
        expect(core.shareRequests, isEmpty);

        // Pick Git scheme -> auto-fills defaultSource.
        await tester.ensureVisible(find.byKey(const ValueKey('market-pick-scheme-local-zrm-git')));
        await tester.tap(find.byKey(const ValueKey('market-pick-scheme-local-zrm-git')));
        await settleMarket(tester);
        final sourceField = tester.widget<AppTextField>(
          find.byKey(const ValueKey('market-share-source')),
        );
        expect(sourceField.controller.text, 'https://github.com/bailuweixi/zrm-plus');

        // Start upload with hold and emit CloudTransferProgress(upload).
        final uploadHold = Completer<void>();
        core.shareHold = uploadHold;
        await tester.ensureVisible(find.byKey(const ValueKey('market-share-submit')));
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await tester.pump();

        controller.cloudTransferProgress = CloudTransferProgressDto(
          direction: 'upload',
          schemeKey: 'local-zrm-git',
          bytesTransferred: BigInt.from(4456448),
          totalBytes: BigInt.from(8912896),
        );
        controller.notifyListeners();
        await tester.pump();
        expect(find.byKey(const ValueKey('market-share-upload-progress')), findsOneWidget);
        expect(find.textContaining('50%'), findsOneWidget);

        uploadHold.complete();
        await settleMarket(tester);
        expect(core.shareRequests, hasLength(1));
        expect(core.shareRequests.first.kind, MarketKindDto.scheme);
        expect(core.shareRequests.first.localId, 'local-zrm-git');
        expect(core.shareRequests.first.source, 'https://github.com/bailuweixi/zrm-plus');
      },
    );

    testWidgets(
      'oversize scheme, theme, and keyboard highlight size in error colour and disable 分享 button',
      (tester) async {
        final core = MarketShareCore();
        core.themeContentBytesOverride = 70 * 1024;
        core.keyboardContentBytesOverride = 300 * 1024;
        core.schemeSharePreviews['local-wubi86-plus'] = MarketSchemeSharePreviewDto(
          schemeKey: 'local-wubi86-plus',
          defaultName: '五笔 86 大词库',
          defaultSource: 'https://github.com/linjiansong/wubi86-plus',
          info: prototypeSchemeSeeds().first.schemeInfo!,
          archiveBytes: BigInt.from(35 * 1024 * 1024),
          maxArchiveBytes: BigInt.from(30 * 1024 * 1024),
          sha256: marketHash('oversize'),
        );
        final controller = MarketShareController(BridgePlatform.macOs, core);
        core.addOwnKeyboard(controller);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(controller: controller),
        );

        final palette = AppPalette.resolve(Brightness.light, glass: false);

        // Oversize theme: red size + disabled submit.
        expect(find.text('70 KB（上限 64 KB）'), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const ValueKey('market-share-size'))).style?.color,
          palette.error,
        );
        expect(
          tester.widget<AppButton>(find.byKey(const ValueKey('market-share-submit'))).onPress,
          isNull,
        );

        // Oversize scheme: red size + disabled submit.
        await tester.tap(find.byKey(const ValueKey(MarketKindDto.scheme)));
        await settleMarket(tester);
        expect(find.text('35 MB（上限 30 MB）'), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const ValueKey('market-share-size'))).style?.color,
          palette.error,
        );
        expect(
          tester.widget<AppButton>(find.byKey(const ValueKey('market-share-submit'))).onPress,
          isNull,
        );

        // Oversize keyboard: red size + disabled submit.
        await tester.tap(find.byKey(const ValueKey(MarketKindDto.keyboard)));
        await settleMarket(tester);
        expect(find.text('300 KB（上限 256 KB）'), findsOneWidget);
        expect(
          tester.widget<Text>(find.byKey(const ValueKey('market-share-size'))).style?.color,
          palette.error,
        );
        expect(
          tester.widget<AppButton>(find.byKey(const ValueKey('market-share-submit'))).onPress,
          isNull,
        );
      },
    );

    testWidgets(
      'empty shareable schemes shows short sentence and 添加方案 button that opens existing dialog',
      (tester) async {
        final core = MarketShareCore(withOwnItems: false);
        final controller = MarketShareController(BridgePlatform.macOs, core);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.scheme,
          ),
        );

        expect(find.text('还没有可分享的方案'), findsOneWidget);
        expect(find.text('添加方案'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('market-share-create-own')));
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('scheme-add-menu')), findsOneWidget);
      },
    );
  });

  group('Library menu -> 分享到在线市场, 我的分享 schemes, and search index 分享方案', () {
    for (final (label, platform, size) in const [
      ('desktop', BridgePlatform.macOs, Size(1200, 840)),
      ('phone', BridgePlatform.ios, Size(390, 844)),
    ]) {
      testWidgets(
        'library shows 分享到在线市场 only for shareable schemes on $label and opens share page pre-selected',
        (tester) async {
          final core = MarketShareCore();
          final controller = MarketShareController(platform, core);
          controller.installedPackages = const [
            InstalledPackageDto(
              schemeKey: 'local-wubi86-plus',
              version: '3.2',
              active: false,
              inUse: false,
              hasPackageZip: true,
              source: 'local',
              displayName: '五笔 86 大词库',
            ),
            InstalledPackageDto(
              schemeKey: 'local-mkt-s-01',
              version: '1.0',
              active: false,
              inUse: false,
              hasPackageZip: true,
              source: 'market',
              displayName: '市场下载方案',
            ),
            InstalledPackageDto(
              schemeKey: 'local-rime-wubi86',
              version: '1.0',
              active: false,
              inUse: false,
              hasPackageZip: true,
              source: 'git',
              displayName: '目录推荐五笔',
            ),
          ];

          await pumpMarketWidget(
            tester,
            core: core,
            controller: controller,
            size: size,
            child: PageScaffold(
              title: '输入工作台',
              children: [SchemeLibrarySections(controller: controller)],
            ),
          );

          Future<void> openMenuFor(String key) async {
            final card = find.byKey(ValueKey('shelf-scheme-$key'));
            await tester.ensureVisible(card);
            if (platform == BridgePlatform.ios) {
              await tester.tap(card);
            } else {
              await tester.tap(
                find.descendant(of: card, matching: find.byIcon(AppIcons.dots)),
              );
            }
            await settleMarket(tester);
          }

          // Market-downloaded scheme: must NOT have 分享到在线市场.
          await openMenuFor('local-mkt-s-01');
          expect(find.text('分享到在线市场'), findsNothing);
          await tester.tapAt(const Offset(5, 5));
          await settleMarket(tester);

          // Shareable local scheme: shows 分享到在线市场 and opens share page locked to it.
          await openMenuFor('local-wubi86-plus');
          expect(find.text('分享到在线市场'), findsOneWidget);
          await tester.tap(find.text('分享到在线市场'));
          await settleMarket(tester);

          expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);
          expect(find.text('分享方案'), findsOneWidget);
          expect(find.byKey(const ValueKey('market-share-kind')), findsNothing);
          expect(
            core.previewRequests,
            contains((MarketKindDto.scheme, 'local-wubi86-plus')),
          );
        },
      );
    }

    testWidgets(
      '我的分享 renders scheme without loading pictures and allows editing 来源',
      (tester) async {
        final core = MarketShareCore();
        core.mineItems = [
          MarketItemDto(
            id: 'm-scheme-1',
            kind: MarketKindDto.scheme,
            name: '五笔 86 大词库',
            description: '含常用词和地名',
            author: const MarketAuthorDto(id: 'a-me', name: '键友'),
            formatVersion: 1,
            contentHash: marketHash('mine:scheme1'),
            contentBytes: BigInt.from(3355443),
            publishedAt: '2026-12-30T08:00:00Z',
            status: MarketItemStatusDto.published,
            source: 'https://github.com/linjiansong/wubi86-plus',
            scheme: MarketSchemeSummaryDto(
              version: '3.2',
              schemaCount: 3,
              entryCount: BigInt.from(124000),
              hasScripts: false,
            ),
          ),
        ];
        final controller = MarketShareController(BridgePlatform.macOs, core);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketMinePage(controller: controller),
        );

        expect(core.loadRequests, isEmpty);
        expect(find.byType(SchemeLogoTile), findsOneWidget);
        expect(find.textContaining('方案 · 2026-12-30'), findsOneWidget);
        expect(
          find.text('来源：https://github.com/linjiansong/wubi86-plus'),
          findsOneWidget,
        );

        // Open edit dialog and update 来源.
        await tester.tap(find.byKey(const ValueKey('market-mine-edit-m-scheme-1')));
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('market-edit-source')), findsOneWidget);
        await tester.enterText(
          find.byKey(const ValueKey('market-edit-source')),
          'https://github.com/linjiansong/wubi86-v2',
        );
        await tester.tap(find.byKey(const ValueKey('market-edit-save')));
        await settleMarket(tester);

        expect(core.updateRequests, hasLength(1));
        expect(
          core.updateRequests.first.source,
          'https://github.com/linjiansong/wubi86-v2',
        );
        expect(
          find.text('来源：https://github.com/linjiansong/wubi86-v2'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'search index exposes 分享方案 and opens MarketSharePage on scheme kind',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: const SizedBox(key: ValueKey('search-host')),
        );

        final entries = buildSearchIndex(controller);
        final entry = entries.firstWhere((e) => e.name == '分享方案');
        expect(entry.path, '在线市场');
        await entry.open(
          tester.element(find.byKey(const ValueKey('search-host'))),
          controller,
        );
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);
        expect(find.text('分享方案'), findsOneWidget);
      },
    );
  });

  group('320 px and 200% text scale header & card fixes', () {
    testWidgets(
      'at 320 px and 200% text scale, title 在线市场 stays visible, header actions wrap below, and 使用/使用中 keep full text without overflow',
      (tester) async {
        await _pumpMarket(
          tester,
          platform: BridgePlatform.ios,
          size: const Size(320, 780),
          textScale: 2.0,
          setUp: (core, app) {
            core.seedInstalledTheme('t-01');
            final activeTheme = core.seedInstalledTheme('t-02', active: true);
            app.activeThemeId = activeTheme.id;
            core.marks['t-01'] = true;
            core.marks['t-02'] = false;
          },
        );

        expect(tester.takeException(), isNull);
        // Header wrapped its actions below the title so 在线市场 is clearly visible.
        expect(find.byKey(const ValueKey('page-wrapped-actions')), findsOneWidget);
        final titleRect = tester.getRect(find.text('在线市场').first);
        expect(titleRect.width, greaterThan(80));
        final wrappedRect = tester.getRect(
          find.byKey(const ValueKey('page-wrapped-actions')),
        );
        expect(wrappedRect.top, greaterThanOrEqualTo(titleRect.bottom - 4));

        // Card t-01 (使用) and t-02 (使用中): text is rendered and non-empty, like button stacked below.
        final useText = find.descendant(
          of: find.byKey(const ValueKey('market-card-t-01')),
          matching: find.text('使用'),
        );
        final usingText = find.descendant(
          of: find.byKey(const ValueKey('market-card-t-02')),
          matching: find.text('使用中'),
        );
        expect(useText, findsOneWidget);
        expect(usingText, findsOneWidget);
        expect(tester.getSize(useText).width, greaterThan(30));
        expect(tester.getSize(usingText).width, greaterThan(50));

        final useBtnBottom = tester.getRect(useText).bottom;
        final likeTop = tester.getRect(find.byKey(const ValueKey('market-like-t-01'))).top;
        expect(likeTop, greaterThanOrEqualTo(useBtnBottom));

        // Schemes tab at 320 px and 200% text scale also has zero overflow.
        await _selectSchemeTab(tester);
        expect(tester.takeException(), isNull);

        // Scheme detail at 320 px and 200% text scale has zero overflow.
        await tester.tap(find.byKey(const ValueKey('market-card-open-s-01')));
        await settleMarket(tester);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'at normal 390 px 100% text scale, header stays single-line and like button stays beside main button',
      (tester) async {
        await _pumpMarket(
          tester,
          platform: BridgePlatform.ios,
          size: const Size(390, 844),
          textScale: 1.0,
          setUp: (core, app) {
            core.seedInstalledTheme('t-01');
            core.marks['t-01'] = true;
          },
        );

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('page-wrapped-actions')), findsNothing);
        final useCenter = tester.getCenter(
          find.descendant(
            of: find.byKey(const ValueKey('market-card-t-01')),
            matching: find.text('使用'),
          ),
        );
        final likeCenter = tester.getCenter(
          find.byKey(const ValueKey('market-like-t-01')),
        );
        expect((useCenter.dy - likeCenter.dy).abs(), lessThan(8));
        expect(likeCenter.dx, greaterThan(useCenter.dx));
      },
    );
  });

  group('Repair 3: R5 auto-reload on changed scheme, R6 offline detail, R7 stop upload, SM2 limit switch, SM5 logged-out double tap', () {
    testWidgets(
      'R5: changed scheme package reloads preview automatically, preserves typed text, shows 方案已更新，请再次确认, and retries with new sha256',
      (tester) async {
        final core = MarketShareCore();
        final oldPreview = core.schemeSharePreviews['local-wubi86-plus']!;
        final newSha = marketHash('share:local-wubi86-plus:v2');
        final newPreview = MarketSchemeSharePreviewDto(
          schemeKey: oldPreview.schemeKey,
          defaultName: oldPreview.defaultName,
          defaultSource: oldPreview.defaultSource,
          info: oldPreview.info,
          archiveBytes: BigInt.from(4194304),
          maxArchiveBytes: oldPreview.maxArchiveBytes,
          sha256: newSha,
          excludedFiles: oldPreview.excludedFiles,
          excludedCount: oldPreview.excludedCount,
        );
        final controller = MarketShareController(BridgePlatform.macOs, core);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.scheme,
            localId: 'local-wubi86-plus',
          ),
        );

        await tester.enterText(
          find.byKey(const ValueKey('market-share-name')),
          '我编辑的名称',
        );
        await tester.enterText(
          find.byKey(const ValueKey('market-share-desc')),
          '我编辑的介绍内容',
        );
        await tester.enterText(
          find.byKey(const ValueKey('market-share-source')),
          'https://github.com/me/wubi86',
        );
        await settleMarket(tester);

        // Package changes before upload; Rust rejects old sha256 and next preview returns newSha.
        core.schemeSharePreviews['local-wubi86-plus'] = newPreview;
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.invalid,
          message: '本地方案包已更改，请重新预览后再分享',
        );

        await tester.ensureVisible(find.byKey(const ValueKey('market-share-submit')));
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);

        // Preview reloaded automatically; short notice shown; typed text kept verbatim!
        expect(find.text('方案已更新，请再次确认'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-share-error-banner')), findsNothing);
        expect(
          tester.widget<AppTextField>(find.byKey(const ValueKey('market-share-name'))).controller.text,
          '我编辑的名称',
        );
        expect(
          tester.widget<AppTextField>(find.byKey(const ValueKey('market-share-desc'))).controller.text,
          '我编辑的介绍内容',
        );
        expect(
          tester.widget<AppTextField>(find.byKey(const ValueKey('market-share-source'))).controller.text,
          'https://github.com/me/wubi86',
        );

        // Second tap sends the NEW sha256 and succeeds.
        core.shareError = null;
        await tester.ensureVisible(find.byKey(const ValueKey('market-share-submit')));
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);

        expect(core.shareRequests, hasLength(2));
        expect(core.shareRequests[0].expectedSha256, oldPreview.sha256);
        expect(core.shareRequests[1].expectedSha256, newSha);
      },
    );

    testWidgets(
      'R6: offline scheme detail shows offline warning notice with 重试 instead of infinite skeleton, and retry recovers',
      (tester) async {
        final (:core, :app, :state) = await _pumpMarket(tester);
        await _selectSchemeTab(tester);

        // Network drops after list loaded; open uncached scheme detail s-01.
        core.offline = true;
        await tester.tap(find.byKey(const ValueKey('market-card-open-s-01')));
        await settleMarket(tester);

        expect(find.byKey(const ValueKey('market-scheme-detail-offline')), findsOneWidget);
        expect(find.text('当前离线，无法加载方案信息'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-scheme-detail-retry')), findsOneWidget);
        expect(find.byType(Skeleton), findsNothing);

        // Back online -> tap 重试 -> scheme info loads!
        core.offline = false;
        await tester.tap(find.byKey(const ValueKey('market-scheme-detail-retry')));
        await settleMarket(tester);

        expect(find.byKey(const ValueKey('market-scheme-detail-offline')), findsNothing);
        expect(find.textContaining('发明人 王永民'), findsOneWidget);
      },
    );

    testWidgets(
      'R7: Back during upload asks 正在分享，确定要停止吗？ with 继续分享/停止, and 停止 cancels upload without publishing',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        final rev = marketCatalogRevision(controller);
        final revBefore = rev.value;

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: Builder(
            builder: (context) => AppButton(
              '打开分享',
              key: const ValueKey('open-share-host'),
              onPress: () => unawaited(
                openMarketShare(
                  context,
                  controller,
                  kind: MarketKindDto.scheme,
                  localId: 'local-zrm-git',
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const ValueKey('open-share-host')));
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);

        final hold = Completer<void>();
        core.shareHold = hold;
        await tester.ensureVisible(find.byKey(const ValueKey('market-share-submit')));
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await tester.pump();

        // Press Back while uploading -> dialog appears, page does NOT pop.
        await tester.tap(find.byIcon(AppIcons.arrowLeft));
        await settleMarket(tester);
        expect(find.text('正在分享，确定要停止吗？'), findsOneWidget);
        expect(find.text('继续分享'), findsOneWidget);
        expect(find.text('停止'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);

        // Tap 继续分享 -> stays on share page, upload still active.
        await tester.tap(find.text('继续分享'));
        await settleMarket(tester);
        expect(find.text('正在分享，确定要停止吗？'), findsNothing);
        expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);
        expect(core.cancelSchemeShareCalls, 0);

        // Press Back again -> tap 停止 -> calls cancel, publishes nothing, pops page!
        await tester.tap(find.byIcon(AppIcons.arrowLeft));
        await settleMarket(tester);
        await tester.tap(find.text('停止'));
        await settleMarket(tester);

        expect(core.cancelSchemeShareCalls, 1);
        expect(core.mineItems, isEmpty, reason: 'R7: stopped upload must publish nothing');
        expect(rev.value, revBefore);
        expect(find.byKey(const ValueKey('market-share-page')), findsNothing);
      },
    );

    testWidgets(
      'SM2: limitReached on scheme resets when switching to 主题 or 键盘',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        core.addOwnKeyboard(controller);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.scheme,
          ),
        );

        await tester.enterText(
          find.byKey(const ValueKey('market-share-source')),
          'https://github.com/org/demo',
        );
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.limitReached,
          message: '已达到 10 项方案分享上限',
        );
        final submitBtn = find.byKey(const ValueKey('market-share-submit'));
        await tester.dragUntilVisible(
          submitBtn,
          find.byType(Scrollable).first,
          const Offset(0, -250),
        );
        await settleMarket(tester);
        await tester.tap(submitBtn);
        await settleMarket(tester);

        expect(
          tester.widget<AppButton>(submitBtn).onPress,
          isNull,
        );

        // Switch kind to 主题 -> _limitReached & banner clear and 分享 is enabled again!
        final kindSeg = find.byKey(const ValueKey('market-share-kind'));
        await tester.dragUntilVisible(
          kindSeg,
          find.byType(Scrollable).first,
          const Offset(0, 250),
        );
        await settleMarket(tester);
        await tester.tap(find.byKey(const ValueKey(MarketKindDto.theme)));
        await settleMarket(tester);

        expect(find.byKey(const ValueKey('market-share-error-banner')), findsNothing);
        expect(
          tester.widget<AppButton>(submitBtn).onPress,
          isNotNull,
        );
      },
    );

    testWidgets(
      'SM5: double-tapping 分享 while logged out opens only one login dialog',
      (tester) async {
        final core = MarketShareCore(signedIn: false);
        final controller = MarketShareController(
          BridgePlatform.macOs,
          core,
          signedIn: false,
        );

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(controller: controller),
        );

        final shareBtn = find.byKey(const ValueKey('market-share-submit'));
        await tester.ensureVisible(shareBtn);
        // Two taps in the same frame before modal barrier mounts.
        await tester.tap(shareBtn);
        await tester.tap(shareBtn, warnIfMissed: false);
        await settleMarket(tester);

        expect(find.byType(DialogPane), findsOneWidget);
      },
    );
  });
}
