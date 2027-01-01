import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_library_page.dart';
import 'package:keytao/src/ui/features/market/market_mine_page.dart';
import 'package:keytao/src/ui/features/market/market_share_page.dart';
import 'package:keytao/src/ui/features/market/market_share_support.dart';
import 'package:keytao/src/ui/features/skin/skin_page.dart';
import 'package:keytao/src/ui/features/skin/theme_thumbnail.dart'
    show ThemeThumbnail;

import 'market_fixture.dart';
import 'skin_fixture.dart' show byLabel;

void main() {
  group('MarketSharePage', () {
    testWidgets(
      'picks own theme/keyboard, previews via share_preview, shows own-picture note only when hasOwnPictures',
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

        // First own theme is selected by default; preview loaded via share_preview.
        expect(find.text('分享到在线市场'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-share-kind')), findsOneWidget);
        expect(
          core.previewRequests,
          contains((MarketKindDto.theme, 'my.celadon')),
        );
        expect(find.byKey(const ValueKey('market-own-picture-note')), findsNothing);
        expect(find.text('6/64'), findsOneWidget);
        expect(find.text('0/200'), findsOneWidget);

        // Selecting theme with own picture shows 「图片会公开，请确认你有权分享。」.
        await tester.tap(find.byKey(const ValueKey('market-pick-theme-my.mist')));
        await settleMarket(tester);
        expect(
          core.previewRequests,
          contains((MarketKindDto.theme, 'my.mist')),
        );
        expect(find.text('图片会公开，请确认你有权分享。'), findsOneWidget);
        expect(find.text('8/64'), findsOneWidget);

        // Switching to keyboard shows own keyboards and loads keyboard preview.
        await tester.tap(byLabel('键盘'));
        await settleMarket(tester);
        expect(
          core.previewRequests,
          contains((MarketKindDto.keyboard, 'custom.1')),
        );
        expect(find.text('键盘预览'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-own-picture-note')), findsNothing);
      },
    );

    testWidgets(
      'skips picker when opened from an item menu (locked mode)',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.theme,
            localId: 'my.mist',
          ),
        );

        expect(find.byKey(const ValueKey('market-share-kind')), findsNothing);
        expect(find.byKey(const ValueKey('market-pick-theme-my.celadon')), findsNothing);
        expect(
          core.previewRequests,
          [(MarketKindDto.theme, 'my.mist')],
        );
        expect(find.text('图片会公开，请确认你有权分享。'), findsOneWidget);
      },
    );

    testWidgets(
      'counts Unicode scalar values like the server (emoji counts as 1, not 2)',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.theme,
            localId: 'my.celadon',
          ),
        );

        // 63 ASCII chars + 1 supplementary emoji = 64 Unicode scalar values (65 UTF-16 code units).
        final name64 = '${'a' * 63}🎉';
        expect(name64.length, 65);
        expect(marketCharCount(name64), 64);

        final nameField = find.descendant(
          of: find.byKey(const ValueKey('market-share-name')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(nameField, name64);
        await settleMarket(tester);
        expect(find.text('64/64'), findsOneWidget);

        // Description with 2 emojis + 3 CJK chars = 5 runes.
        final descField = find.descendant(
          of: find.byKey(const ValueKey('market-share-desc')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(descField, '很耐看🎉✨');
        await settleMarket(tester);
        expect(find.text('5/200'), findsOneWidget);

        // Submitting succeeds with the full 64-rune name intact.
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);
        expect(core.shareRequests, hasLength(1));
        expect(core.shareRequests.single.name, name64);
        expect(core.shareRequests.single.description, '很耐看🎉✨');
      },
    );

    testWidgets(
      'running state, double-tap never sends twice, success toasts 已分享, updates bridge and opens 我的分享',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        final hold = Completer<void>();
        core.shareHold = hold;

        final revision = marketCatalogRevision(controller);
        final beforeRevision = revision.value;

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.theme,
            localId: 'my.celadon',
          ),
        );

        final submitBtn = find.byKey(const ValueKey('market-share-submit'));
        await tester.tap(submitBtn);
        await tester.pump();
        // Button is busy and a second tap does not send another request.
        expect(tester.widget<AppButton>(submitBtn).busy, isTrue);
        await tester.tap(submitBtn);
        await tester.pump();
        expect(core.shareRequests, hasLength(1));

        hold.complete();
        await settleMarket(tester);

        expect(revision.value, beforeRevision + 1);
        expect(find.text('已分享'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-mine-page')), findsOneWidget);
        expect(find.text('青瓷 · 夏'), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'not logged in opens login dialog and continues submitting what was typed afterwards',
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
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.theme,
            localId: 'my.celadon',
          ),
        );

        final nameField = find.descendant(
          of: find.byKey(const ValueKey('market-share-name')),
          matching: find.byType(EditableText),
        );
        final descField = find.descendant(
          of: find.byKey(const ValueKey('market-share-desc')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(nameField, '我的青瓷配色');
        await tester.enterText(descField, '白天柔和，夜晚护眼');
        await settleMarket(tester);

        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);

        // Login dialog is open; share has not been sent yet.
        expect(find.byKey(const ValueKey('login-browser-button')), findsOneWidget);
        expect(core.shareRequests, isEmpty);

        // Expand password login and sign in.
        await tester.tap(find.text('或使用账号密码直接登录'));
        await settleMarket(tester);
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
        await settleMarket(tester);

        // Continues automatically with exactly what was typed.
        expect(core.shareRequests, hasLength(1));
        expect(core.shareRequests.single.name, '我的青瓷配色');
        expect(core.shareRequests.single.description, '白天柔和，夜晚护眼');
        expect(find.byKey(const ValueKey('market-mine-page')), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'handles textRejected, limitReached, offline, rateLimited with wait time, unauthorized, other server errors, never losing typed text, and retry makes no duplicate',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.theme,
            localId: 'my.celadon',
          ),
        );

        final nameField = find.descendant(
          of: find.byKey(const ValueKey('market-share-name')),
          matching: find.byType(EditableText),
        );
        final descField = find.descendant(
          of: find.byKey(const ValueKey('market-share-desc')),
          matching: find.byType(EditableText),
        );
        const typedName = '松烟墨韵';
        const typedDesc = '保留清晰对比度的自调主题';
        await tester.enterText(nameField, typedName);
        await tester.enterText(descField, typedDesc);
        await settleMarket(tester);

        Future<void> tapShare() async {
          await tester.tap(find.byKey(const ValueKey('market-share-submit')));
          await settleMarket(tester);
        }

        // 1. textRejected shown at the field; typed text preserved.
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.textRejected,
          message: '名称或介绍包含不允许的内容，请修改后重试',
        );
        await tapShare();
        expect(find.text('名称或介绍包含不允许的内容，请修改后重试'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-share-error-banner')), findsNothing);
        expect(tester.widget<EditableText>(nameField).controller.text, typedName);
        expect(tester.widget<EditableText>(descField).controller.text, typedDesc);

        // 2. offline error; typed text preserved.
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.offline,
          message: '网络不可用，请检查网络连接',
        );
        await tapShare();
        expect(find.text('网络不可用，请检查网络连接'), findsOneWidget);
        expect(tester.widget<EditableText>(nameField).controller.text, typedName);
        expect(tester.widget<EditableText>(descField).controller.text, typedDesc);

        // 3. rateLimited with Retry-After waiting time; typed text preserved.
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.rateLimited,
          message: '上传过于频繁',
          retryAfterSecs: 90,
        );
        await tapShare();
        expect(find.textContaining('1 分 30 秒'), findsOneWidget);
        expect(tester.widget<EditableText>(nameField).controller.text, typedName);
        expect(tester.widget<EditableText>(descField).controller.text, typedDesc);

        // 4. arbitrary server error shows server's Chinese text.
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.unavailable,
          message: '服务正在维护，请稍后再试',
        );
        await tapShare();
        expect(find.text('服务正在维护，请稍后再试'), findsOneWidget);
        expect(tester.widget<EditableText>(nameField).controller.text, typedName);

        // 5. login ended (unauthorized): reloads session, shows relogin action, keeps text.
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.unauthorized,
          message: '登录状态已过期，请重新登录',
        );
        await tapShare();
        expect(find.text('登录状态已过期，请重新登录'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-share-relogin')), findsOneWidget);
        expect(controller.accountUser, isNull);
        expect(tester.widget<EditableText>(nameField).controller.text, typedName);
        expect(tester.widget<EditableText>(descField).controller.text, typedDesc);

        // Sign back in and test limitReached.
        core.account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        await controller.reloadAccountSession(checkSchemeProfile: false);
        await settleMarket(tester);
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.limitReached,
          message: '已达到 30 项分享上限，请先在「我的分享」中撤下部分内容',
        );
        await tapShare();
        expect(find.text('已达到 30 项分享上限，请先在「我的分享」中撤下部分内容'), findsOneWidget);
        expect(
          tester.widget<AppButton>(find.byKey(const ValueKey('market-share-submit'))).onPress,
          isNull,
        );
        expect(tester.widget<EditableText>(nameField).controller.text, typedName);
      },
    );

    testWidgets(
      'retry after transient error never creates a duplicate item',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);

        // Simulate server already persisted the item before network dropped on first attempt.
        core.mineItems = [
          MarketItemDto(
            id: 'm-existing',
            kind: MarketKindDto.theme,
            name: '青瓷 · 夏',
            description: '',
            author: const MarketAuthorDto(id: 'a-me', name: '键友'),
            formatVersion: 3,
            contentHash: 'theme:my.celadon'.padRight(64, '0').substring(0, 64),
            contentBytes: BigInt.from(2048),
            publishedAt: '2026-12-28T09:00:00Z',
            status: MarketItemStatusDto.published,
          ),
        ];

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(
            controller: controller,
            kind: MarketKindDto.theme,
            localId: 'my.celadon',
          ),
        );

        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.offline,
          message: '网络连接中断，请重试',
        );
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);
        expect(find.text('网络连接中断，请重试'), findsOneWidget);

        // Retry succeeds without creating a second item.
        core.shareError = null;
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);
        expect(core.mineItems, hasLength(1));
        expect(core.mineItems.single.id, 'm-existing');
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'shows empty state with way to create one when user has no own theme or keyboard',
      (tester) async {
        final core = MarketShareCore(withOwnItems: false);
        final controller = MarketShareController(BridgePlatform.macOs, core);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketSharePage(controller: controller),
        );

        expect(find.text('还没有可分享的个人主题'), findsOneWidget);
        expect(find.text('编辑主题'), findsOneWidget);
        expect(
          tester.widget<AppButton>(find.byKey(const ValueKey('market-share-submit'))).onPress,
          isNull,
        );

        // Switch to keyboard: also empty with way to create one.
        await tester.tap(byLabel('键盘'));
        await settleMarket(tester);
        expect(find.text('还没有可分享的自定义键盘'), findsOneWidget);
        expect(find.text('编辑键盘'), findsOneWidget);
        expect(
          tester.widget<AppButton>(find.byKey(const ValueKey('market-share-submit'))).onPress,
          isNull,
        );
      },
    );
  });

  group('MarketMinePage', () {
    testWidgets(
      'shows loading, list with status & hidden reason, edits name/desc, withdraws after one question, and notifies public list refresh bridge',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        core.seedPrototypeMine(controller);
        final hold = Completer<void>();
        core.mineHold = hold;

        final revision = marketCatalogRevision(controller);
        final startRev = revision.value;

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketMinePage(controller: controller),
        );

        // Loading state while request is in flight.
        expect(find.byKey(const ValueKey('market-mine-loading')), findsOneWidget);

        hold.complete();
        core.mineHold = null;
        await settleMarket(tester);

        // All 3 items shown with states and takedown reason.
        expect(find.text('青瓷 · 夏'), findsOneWidget);
        expect(find.text('键道分号自定义版'), findsOneWidget);
        expect(find.text('晚霞海面'), findsOneWidget);
        expect(find.text('已发布'), findsNWidgets(2));
        expect(find.text('已下架'), findsOneWidget);
        expect(find.text('下架原因：介绍内容包含外部推广链接，已按规则下架'), findsOneWidget);

        // Edit name & description: textRejected keeps dialog & typed text; retry succeeds & signals refresh bridge.
        await tester.tap(find.byKey(const ValueKey('market-mine-edit-m-01')));
        await settleMarket(tester);
        final editName = find.descendant(
          of: find.byKey(const ValueKey('market-edit-name')),
          matching: find.byType(EditableText),
        );
        final editDesc = find.descendant(
          of: find.byKey(const ValueKey('market-edit-desc')),
          matching: find.byType(EditableText),
        );
        await tester.enterText(editName, '青瓷 · 仲夏');
        await tester.enterText(editDesc, '更新后的简介');
        await settleMarket(tester);

        core.updateError = const MarketErrorDto(
          code: MarketErrorCodeDto.textRejected,
          message: '名称或介绍包含不允许的内容，请修改后重试',
        );
        await tester.tap(find.byKey(const ValueKey('market-edit-save')));
        await settleMarket(tester);
        expect(find.text('名称或介绍包含不允许的内容，请修改后重试'), findsOneWidget);
        expect(tester.widget<EditableText>(editName).controller.text, '青瓷 · 仲夏');
        expect(tester.widget<EditableText>(editDesc).controller.text, '更新后的简介');

        core.updateError = null;
        await tester.tap(find.byKey(const ValueKey('market-edit-save')));
        await settleMarket(tester);
        expect(find.text('青瓷 · 仲夏'), findsOneWidget);
        expect(find.text('更新后的简介'), findsOneWidget);
        expect(revision.value, startRev + 1);

        // Withdraw asks one question: cancel keeps item, confirm removes item & signals refresh bridge.
        await tester.tap(find.byKey(const ValueKey('market-mine-withdraw-m-02')));
        await settleMarket(tester);
        expect(find.text('撤下「键道分号自定义版」？'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await settleMarket(tester);
        expect(find.byKey(const ValueKey('market-mine-card-m-02')), findsOneWidget);
        expect(core.withdrawRequests, isEmpty);

        await tester.tap(find.byKey(const ValueKey('market-mine-withdraw-m-02')));
        await settleMarket(tester);
        await tester.tap(
          find.descendant(
            of: find.byType(DialogPane),
            matching: find.widgetWithText(AppButton, '撤下'),
          ),
        );
        await settleMarket(tester);
        expect(core.withdrawRequests, ['m-02']);
        expect(find.byKey(const ValueKey('market-mine-card-m-02')), findsNothing);
        expect(revision.value, startRev + 2);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets('shows empty state and offline state with retry', (tester) async {
      final core = MarketShareCore();
      final controller = MarketShareController(BridgePlatform.macOs, core);
      core.mineError = const MarketErrorDto(
        code: MarketErrorCodeDto.offline,
        message: '网络不可用，请检查网络连接',
      );

      await pumpMarketWidget(
        tester,
        core: core,
        controller: controller,
        child: MarketMinePage(controller: controller),
      );

      expect(find.text('网络不可用，请检查网络连接'), findsOneWidget);
      expect(find.byKey(const ValueKey('market-mine-retry-button')), findsOneWidget);

      // Retry succeeds with empty list.
      core.mineError = null;
      await tester.tap(find.byKey(const ValueKey('market-mine-retry-button')));
      await settleMarket(tester);
      expect(find.text('还没有分享过内容'), findsOneWidget);
    });
  });

  group('Own theme & keyboard menu entries', () {
    for (final (label, platform, size) in const [
      ('desktop', BridgePlatform.macOs, Size(1200, 820)),
      ('phone', BridgePlatform.ios, Size(390, 844)),
    ]) {
      testWidgets(
        'theme menu shows 分享到在线市场 only for own themes on $label',
        (tester) async {
          final core = MarketShareCore();
          final controller = MarketShareController(platform, core);
          controller.activePage = AppPage.skin;

          await pumpMarketWidget(
            tester,
            core: core,
            controller: controller,
            size: size,
            child: SkinPage(controller: controller),
          );

          // Built-in theme: menu must NOT have 「分享到在线市场」.
          final builtInMenu = byLabel('留白 主题操作');
          await Scrollable.ensureVisible(
            tester.element(builtInMenu),
            alignment: 0.5,
          );
          await settleMarket(tester);
          await tester.tap(builtInMenu);
          await settleMarket(tester);
          expect(find.text('复制分享串'), findsOneWidget);
          expect(find.text('分享到在线市场'), findsNothing);

          // Dismiss menu by tapping outside.
          await tester.tapAt(const Offset(10, 10));
          await settleMarket(tester);

          // Expand 「定制」 grid on desktop if collapsed, or scroll sideways on phone.
          final showAll = find.textContaining(RegExp(r'^显示全部 \d+ 套$'));
          if (showAll.evaluate().isNotEmpty) {
            await tester.ensureVisible(showAll);
            await settleMarket(tester);
            await tester.tap(showAll);
            await settleMarket(tester);
          }

          // Own theme (under 「定制」): menu MUST show 「分享到在线市场」 and open MarketSharePage locked to it.
          final customGroup = find.byKey(const ValueKey('theme-group-custom'));
          await tester.drag(
            find.byType(CustomScrollView).first,
            const Offset(0, -320),
          );
          await settleMarket(tester);
          final ownMenu = byLabel('青瓷 · 夏 主题操作');
          if (ownMenu.evaluate().isEmpty) {
            final customStrip = find.descendant(
              of: customGroup,
              matching: find.byType(Scrollable),
            );
            await tester.scrollUntilVisible(
              ownMenu,
              200,
              scrollable: customStrip.first,
            );
            await settleMarket(tester);
          }
          await Scrollable.ensureVisible(
            tester.element(ownMenu),
            alignment: 0.5,
          );
          await settleMarket(tester);
          await tester.tap(ownMenu);
          await settleMarket(tester);
          expect(find.text('分享到在线市场'), findsOneWidget);

          await tester.tap(find.text('分享到在线市场'));
          await settleMarket(tester);
          expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);
          expect(find.byKey(const ValueKey('market-share-kind')), findsNothing);
          expect(
            core.previewRequests,
            contains((MarketKindDto.theme, 'my.celadon')),
          );
        },
      );

      testWidgets(
        'keyboard menu shows 分享到在线市场 only for own keyboards on $label',
        (tester) async {
          final core = MarketShareCore();
          final controller = MarketShareController(platform, core);
          core.addOwnKeyboard(controller, id: 'custom.1', name: '我的自定义键盘');

          await pumpMarketWidget(
            tester,
            core: core,
            controller: controller,
            size: size,
            child: KeyboardLibraryPage(controller: controller),
          );

          // Built-in keyboard: menu must NOT have 「分享到在线市场」.
          final builtInMore = find.byKey(
            const ValueKey('keyboard-more-keytao.qwerty26'),
          );
          await tester.ensureVisible(builtInMore);
          await settleMarket(tester);
          await tester.tap(builtInMore);
          await settleMarket(tester);
          expect(find.text('复制分享串'), findsOneWidget);
          expect(find.text('分享到在线市场'), findsNothing);

          await tester.tapAt(const Offset(10, 10));
          await settleMarket(tester);

          // Own keyboard: menu MUST show 「分享到在线市场」 and open MarketSharePage locked to it.
          final ownMore = find.byKey(const ValueKey('keyboard-more-custom.1'));
          await tester.ensureVisible(ownMore);
          await settleMarket(tester);
          await tester.tap(ownMore);
          await settleMarket(tester);
          expect(find.text('分享到在线市场'), findsOneWidget);

          await tester.tap(find.text('分享到在线市场'));
          await settleMarket(tester);
          expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);
          expect(find.byKey(const ValueKey('market-share-kind')), findsNothing);
          expect(
            core.previewRequests,
            contains((MarketKindDto.keyboard, 'custom.1')),
          );
        },
      );
    }
  });

  group('Accessibility, keyboard focus, and 1.5x text scale', () {
    testWidgets(
      'MarketSharePage renders cleanly at 1.5x text scale with semantics and Tab focus',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          final core = MarketShareCore();
          final controller = MarketShareController(BridgePlatform.ios, core);

          await pumpMarketWidget(
            tester,
            core: core,
            controller: controller,
            size: const Size(390, 844),
            textScale: 1.5,
            child: MarketSharePage(controller: controller),
          );
          expect(tester.takeException(), isNull);
          expect(find.bySemanticsLabel(RegExp('选择类型')), findsOneWidget);
          expect(find.bySemanticsLabel(RegExp('名称')), findsOneWidget);
          expect(find.bySemanticsLabel(RegExp('介绍')), findsOneWidget);
          expect(find.bySemanticsLabel('分享'), findsOneWidget);

          // Keyboard focus moves cleanly with Tab.
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump(const Duration(seconds: 1));
          expect(FocusManager.instance.primaryFocus, isNotNull);
        } finally {
          semantics.dispose();
        }
      },
    );

    testWidgets(
      'MarketMinePage renders cleanly at 1.5x text scale with semantics and Tab focus',
      (tester) async {
        final semantics = tester.ensureSemantics();
        try {
          final core = MarketShareCore();
          final controller = MarketShareController(BridgePlatform.ios, core);
          core.seedPrototypeMine(controller);

          await pumpMarketWidget(
            tester,
            core: core,
            controller: controller,
            size: const Size(390, 844),
            textScale: 1.5,
            child: MarketMinePage(controller: controller),
          );
          expect(tester.takeException(), isNull);
          expect(find.bySemanticsLabel(RegExp('我的分享')), findsOneWidget);

          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump(const Duration(seconds: 1));
          expect(FocusManager.instance.primaryFocus, isNotNull);
        } finally {
          semantics.dispose();
        }
      },
    );
  });

  group('Final round-1 review regression tests (share & mine)', () {
    testWidgets(
      'Finding 1: 503, 404, 429, and unknown errors never show raw object names in share and my shares',
      (tester) async {
        final failures = <({String name, Object error, String expectContains})>[
          (
            name: '503',
            error: const MarketErrorDto(
              code: MarketErrorCodeDto.unavailable,
              message: '',
            ),
            expectContains: '不可用',
          ),
          (
            name: '404',
            error: const MarketErrorDto(
              code: MarketErrorCodeDto.notFound,
              message: '',
            ),
            expectContains: '不存在',
          ),
          (
            name: '429',
            error: const MarketErrorDto(
              code: MarketErrorCodeDto.rateLimited,
              message: '',
              retryAfterSecs: 60,
            ),
            expectContains: '1 分钟',
          ),
          (
            name: 'unknown',
            error: _OpaqueShareError(),
            expectContains: '操作失败',
          ),
        ];

        for (final f in failures) {
          // 1) Share submit error
          final shareCore = MarketShareCore()..shareError = f.error;
          final shareController = MarketShareController(
            BridgePlatform.macOs,
            shareCore,
          );
          await pumpMarketWidget(
            tester,
            core: shareCore,
            controller: shareController,
            child: MarketSharePage(controller: shareController),
          );
          await tester.tap(find.byKey(const ValueKey('market-share-submit')));
          await settleMarket(tester);
          expect(
            find.textContaining('Instance of'),
            findsNothing,
            reason: 'share ${f.name} must not show raw object name',
          );
          expect(
            find.textContaining(f.expectContains),
            findsOneWidget,
            reason: 'share ${f.name} should show Chinese text',
          );

          // 2) My shares load error
          final mineCore = MarketShareCore()..mineError = f.error;
          final mineController = MarketShareController(
            BridgePlatform.macOs,
            mineCore,
          );
          await pumpMarketWidget(
            tester,
            core: mineCore,
            controller: mineController,
            child: MarketMinePage(controller: mineController),
          );
          expect(
            find.textContaining('Instance of'),
            findsNothing,
            reason: 'mine ${f.name} must not show raw object name',
          );
          expect(
            find.textContaining(f.expectContains),
            findsOneWidget,
            reason: 'mine ${f.name} should show Chinese text',
          );
        }
      },
    );

    testWidgets(
      'Finding 6: editing an own share whose contentHash changes keeps its thumbnail picture and reloads',
      (tester) async {
        final core = MarketShareCore()..rotateHashOnUpdate = true;
        final controller = MarketShareController(BridgePlatform.macOs, core);
        core.seedPrototypeMine(controller);

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          child: MarketMinePage(controller: controller),
        );

        final firstCard = find.byKey(const ValueKey('market-mine-card-m-01'));
        expect(
          find.descendant(of: firstCard, matching: find.byType(ThemeThumbnail)),
          findsOneWidget,
        );
        final loadsBefore = core.loadRequests.length;

        // Open edit dialog and save a new name (server returns rotated contentHash).
        await tester.tap(find.byKey(const ValueKey('market-mine-edit-m-01')));
        await settleMarket(tester);
        await tester.enterText(
          find.byKey(const ValueKey('market-edit-name')),
          '青瓷 · 秋',
        );
        await tester.tap(find.byKey(const ValueKey('market-edit-save')));
        await settleMarket(tester);

        expect(find.text('青瓷 · 秋'), findsOneWidget);
        expect(
          find.descendant(of: firstCard, matching: find.byType(ThemeThumbnail)),
          findsOneWidget,
          reason: 'thumbnail must stay rendered after edit rotates contentHash',
        );
        expect(
          core.loadRequests.length,
          greaterThan(loadsBefore),
          reason: 'edited item with new contentHash should reload its preview',
        );
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'Finding 4: MarketSharePage and MarketMinePage headers and button rows fit 320 px across textScale 1.0..2.0',
      (tester) async {
        for (final scale in [1.0, 1.5, 2.0]) {
          final shareCore = MarketShareCore();
          final shareController = MarketShareController(
            BridgePlatform.ios,
            shareCore,
          );
          shareCore.addOwnKeyboard(shareController);
          await pumpMarketWidget(
            tester,
            core: shareCore,
            controller: shareController,
            size: const Size(320, 780),
            textScale: scale,
            child: MarketSharePage(controller: shareController),
          );
          expect(
            tester.takeException(),
            isNull,
            reason: 'MarketSharePage theme overflowed at 320px scale=$scale',
          );

          // Switch to keyboard tab at 320 px
          await tester.tap(find.byKey(const ValueKey(MarketKindDto.keyboard)));
          await settleMarket(tester);
          expect(
            tester.takeException(),
            isNull,
            reason: 'MarketSharePage keyboard overflowed at 320px scale=$scale',
          );

          final mineCore = MarketShareCore();
          final mineController = MarketShareController(
            BridgePlatform.ios,
            mineCore,
          );
          mineCore.seedPrototypeMine(mineController);
          await pumpMarketWidget(
            tester,
            core: mineCore,
            controller: mineController,
            size: const Size(320, 780),
            textScale: scale,
            child: MarketMinePage(controller: mineController),
          );
          expect(
            tester.takeException(),
            isNull,
            reason: 'MarketMinePage overflowed at 320px scale=$scale',
          );

          // Edit dialog at 320 px
          await tester.tap(find.byKey(const ValueKey('market-mine-edit-m-01')));
          await settleMarket(tester);
          expect(
            tester.takeException(),
            isNull,
            reason: 'EditMineDialog overflowed at 320px scale=$scale',
          );
          await tester.tap(find.text('取消'));
          await settleMarket(tester);
        }
      },
    );

    testWidgets(
      'repair F06: back during theme-with-pictures share asks to stop and cancels, plain theme pops immediately',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        final picTheme = core.fork(core.find('keytao.peach'), name: '带图主题');
        core.ownPictureThemeIds.add(picTheme.id);
        final hold = Completer<void>();
        core.shareHold = hold;

        final hostKey = GlobalKey<NavigatorState>();
        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          size: const Size(960, 760),
          child: Navigator(
            key: hostKey,
            onGenerateRoute: (_) => PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => const SizedBox(key: ValueKey('host-root')),
            ),
          ),
        );
        unawaited(
          hostKey.currentState!.push(
            PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => MarketSharePage(
                controller: controller,
                kind: MarketKindDto.theme,
                localId: picTheme.id,
              ),
            ),
          ),
        );
        await settleMarket(tester);

        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await tester.pump();

        // Attempt back pop while uploading theme with pictures -> must show stop confirmation!
        unawaited(hostKey.currentState!.maybePop());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('正在分享，确定要停止吗？'), findsOneWidget);
        expect(find.byKey(const ValueKey('market-share-page')), findsOneWidget);
        await tester.tap(find.text('停止'));
        await settleMarket(tester);
        expect(core.cancelSchemeShareCalls, 1);
        expect(find.byKey(const ValueKey('market-share-page')), findsNothing);
      },
    );

    testWidgets(
      'repair F07: picking another item clears _limitReached so 分享 re-enables',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        final t1 = core.fork(core.find('keytao.peach'), name: '主题一');
        final t2 = core.fork(core.find('keytao.ridge'), name: '主题二');
        core.shareError = const MarketErrorDto(
          code: MarketErrorCodeDto.limitReached,
          message: '已达到 30 项分享上限',
        );

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          size: const Size(960, 760),
          child: MarketSharePage(controller: controller),
        );

        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);
        expect(find.text('已达到 30 项分享上限'), findsOneWidget);

        // Pick the second theme -> _limitReached must clear so 分享 works again!
        core.shareError = null;
        await tester.tap(find.text('主题二'));
        await settleMarket(tester);
        await tester.tap(find.byKey(const ValueKey('market-share-submit')));
        await settleMarket(tester);
        expect(core.shareRequests.any((r) => r.localId == t2.id), isTrue);
        expect(t1.id, isNotEmpty);
        await tester.pump(const Duration(seconds: 5));
      },
    );

    testWidgets(
      'repair F08 (mine): caps concurrent marketLoadPictures to 4 and skips offscreen cards',
      (tester) async {
        final core = MarketShareCore();
        final controller = MarketShareController(BridgePlatform.macOs, core);
        final picId = 'custom-${'9' * 64}';
        for (var i = 0; i < 16; i++) {
          final id = 'm-${i.toString().padLeft(2, '0')}';
          core.mineItems.add(
            MarketItemDto(
              id: id,
              kind: MarketKindDto.theme,
              name: '我的有图主题 $i',
              description: '',
              author: const MarketAuthorDto(id: 'a-me', name: '键友'),
              formatVersion: 3,
              contentHash: marketHash('mine-pic-$i'),
              contentBytes: BigInt.from(1024),
              publishedAt: '2027-01-02T00:00:00Z',
              status: MarketItemStatusDto.published,
              pictures: [
                MarketPictureDto(
                  id: picId,
                  url: 'https://dl.keytao.rea.ink/market/pictures/$id.jpg',
                  previewUrl: 'https://dl.keytao.rea.ink/market/pictures/$id-480.jpg',
                  bytes: BigInt.from(1024),
                  width: 64,
                  height: 64,
                ),
              ],
            ),
          );
          core.itemThemeIds[id] = 'keytao.peach';
        }
        var activePics = 0;
        var peakPics = 0;
        final gates = <Completer<MarketLoadedPicturesDto>>[];
        core.onLoadPictures = (item, full) {
          activePics++;
          if (activePics > peakPics) peakPics = activePics;
          final c = Completer<MarketLoadedPicturesDto>();
          gates.add(c);
          return c.future.whenComplete(() => activePics--);
        };

        await pumpMarketWidget(
          tester,
          core: core,
          controller: controller,
          size: const Size(390, 760),
          child: MarketMinePage(controller: controller),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(
          peakPics,
          lessThanOrEqualTo(4),
          reason: 'MarketMinePage must cap concurrent marketLoadPictures to 4',
        );
        expect(
          gates.length,
          lessThan(16),
          reason: 'MarketMinePage must not eagerly load pictures for all 16 offscreen items',
        );

        while (gates.isNotEmpty) {
          final batch = List<Completer<MarketLoadedPicturesDto>>.of(gates);
          gates.clear();
          for (final g in batch) {
            if (!g.isCompleted) {
              g.complete(const MarketLoadedPicturesDto(dir: '', changed: false));
            }
          }
          await tester.pump();
        }
      },
    );
  });
}

class _OpaqueShareError {}
