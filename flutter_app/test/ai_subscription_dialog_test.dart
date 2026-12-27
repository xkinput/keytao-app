import 'dart:async';
import 'dart:convert';

// The dialog under test still builds flutter/material.dart widgets.
// ignore: deprecated_member_use
import 'package:flutter/material.dart'
    show LinearProgressIndicator, OutlinedButton, TextField;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/features/ai/ai_page.dart';
import 'package:keytao/src/ui/features/ai/plans.dart';
import 'package:keytao/src/ui/onboarding.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/widgets.dart';
import 'package:material_ui/material_ui.dart'
    hide LinearProgressIndicator, OutlinedButton, TextField;

import 'view_fixture.dart';

class _Controller extends ViewController {
  _Controller({
    BridgePlatform platform = BridgePlatform.macOs,
    this.channel = BillingChannel.direct,
    this.channels = const {
      'lantuWechat': true,
      'lantuAlipay': true,
      'afdian': true,
      'manualQr': {'enabled': true},
      'redeemCode': true,
    },
    String status = 'NONE',
  }) : super(platform, appVersion: 'test', userRoot: '') {
    uiSettings = null;
    accountUser = const AccountUserDto(id: 1);
    setStatus(status);
  }

  final BillingChannel channel;
  final Map<String, Object?> channels;
  int claims = 0;
  int orderQueries = 0;
  int redemptionRequests = 0;
  (String, String)? checkout;
  String? redeemedCode;
  Completer<void>? redeemPending;
  final billingEvents = <String>[];
  final openedUrls = <String>[];
  bool failVerification = false;
  bool activateOnRefresh = true;

  @override
  Future<bool> open(String url) async {
    openedUrls.add(url);
    return true;
  }

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {}

  @override
  Future<void> refreshAccountProfile() async {}

  @override
  Future<void> verifyApplePurchase(String jws, String plan) async {
    billingEvents.add('apple:$jws:$plan');
    if (failVerification) throw StateError('verification failed');
  }

  @override
  Future<void> verifyGooglePurchase(
    String token,
    String product,
    String plan,
  ) async {
    billingEvents.add('google:$token:$plan');
    if (failVerification) throw StateError('verification failed');
  }

  void setStatus(String status) {
    final quotas = {
      'dailyPredict': 300,
      'dailyTransform': 20,
      'monthlyPredict': 6000,
      'monthlyTransform': 300,
    };
    aiEntitlement = AiEntitlementState(
      jsonEncode({
        'status': status,
        'canClaimTrial': status == 'NONE',
        'trialDays': 3,
        'trialPredictTotal': 300,
        'trialTransformTotal': 20,
        'daysRemaining': 2,
        'planName': 'Pro',
        'storeAccountTokens': {
          'apple': 'apple-account',
          'google': 'play-account',
        },
        'plans': [
          for (final (tier, monthly, yearly) in [
            ('lite', 600, 4900),
            ('pro', 1200, 9900),
            ('max', 2500, 19900),
          ])
            for (final (cycle, price) in [
              ('monthly', monthly),
              ('yearly', yearly),
            ])
              {
                'tier': tier,
                'priceFen': price,
                'billingCycle': cycle,
                'slug': '${tier}_$cycle',
                'appleProductId': 'apple.${tier}_$cycle',
                'googleProductId': 'google.${tier}_$cycle',
                'dailyPredictLimit': 300,
                'monthlyPredictLimit': 6000,
                'dailyTransformLimit': 20,
                'monthlyTransformLimit': 300,
              },
        ],
        'channels': channels,
        'usage': {
          'remaining': {...quotas, 'dailyPredict': 0, 'monthlyTransform': 0},
          'limits': quotas,
          'bonus': {'predict': 0, 'transform': 0},
        },
      }),
    );
  }

  @override
  BillingChannel get billingChannel => channel;

  @override
  Future<void> claimAiTrial() async {
    claims++;
    setStatus('TRIAL');
    notifyListeners();
  }

  @override
  Future<void> redeemAiCode(String code) async {
    redemptionRequests++;
    redeemedCode = code;
    if (redeemPending case final pending?) await pending.future;
    setStatus('ACTIVE');
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> createAiCheckout(
    String plan,
    String channel,
  ) async {
    checkout = (plan, channel);
    return {'orderNo': 'KT01', 'status': 'PENDING', 'amountFen': 1200};
  }

  @override
  Future<Map<String, dynamic>> queryAiOrder(String orderNo) async {
    orderQueries++;
    return {'orderNo': orderNo, 'status': 'PAID'};
  }

  @override
  Future<void> refreshAiEntitlement() async {
    if (activateOnRefresh) setStatus('ACTIVE');
    notifyListeners();
  }
}

Future<void> _pump(
  WidgetTester tester,
  _Controller controller, {
  AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
  Widget? body,
  Size size = const Size(960, 1120),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      home: Scaffold(
        body:
            body ??
            SafeArea(
              child: AiSubscriptionDialog(
                controller: controller,
                entryReason: reason,
              ),
            ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final (reason, status, title) in [
    (AiSubscriptionEntryReason.trialExhausted, 'NONE', '你的体验用量已用完'),
    (AiSubscriptionEntryReason.dailyQuotaExceeded, 'NONE', '今日 AI 用量已用完'),
    (AiSubscriptionEntryReason.monthlyQuotaExceeded, 'NONE', '本月 AI 用量已用完'),
    (AiSubscriptionEntryReason.general, 'TRIAL', '你的体验用量已用完'),
    (AiSubscriptionEntryReason.general, 'EXPIRED', '你的 3 天免费体验已结束'),
    (AiSubscriptionEntryReason.general, 'ACTIVE', '本月 AI 用量已用完'),
  ]) {
    testWidgets('shows $title for ${reason.name} / $status', (tester) async {
      await _pump(tester, _Controller(status: status), reason: reason);
      expect(find.text(title), findsOneWidget);
    });
  }

  for (final action in ['专业 Pro', '升级']) {
    testWidgets('我的 opens subscription from $action', (tester) async {
      final controller = _Controller(status: 'ACTIVE');
      await _pump(tester, controller, body: AppShell(controller: controller));
      await tester.tap(find.bySemanticsLabel('我的'));
      await tester.pumpAndSettle();
      expect(find.text('当前计划'), findsOneWidget);
      expect(find.text('专业 Pro'), findsOneWidget);
      expect(find.byType(AiSubscriptionDialog), findsNothing);
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
      expect(find.byType(AiSubscriptionDialog), findsOneWidget);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
    });
  }

  testWidgets('dedicated AI tab offers a free plan and trial entry', (
    tester,
  ) async {
    final controller = _Controller()..activateOnRefresh = false;
    await _pump(
      tester,
      controller,
      body: AiPage(controller: controller),
    );
    expect(find.text('当前计划'), findsOneWidget);
    expect(find.text('免费版'), findsOneWidget);
    expect(find.byType(AiSubscriptionDialog), findsNothing);
    await tester.tap(find.text('开启试用'));
    await tester.pumpAndSettle();
    expect(find.text('KeyTao AI 订阅'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
  });

  testWidgets('compares all three tiers and updates yearly prices', (
    tester,
  ) async {
    await _pump(tester, _Controller(), size: const Size(960, 720));
    final tiers = ['轻享版 Lite', '专业版 Pro', '旗舰版 Max'].map(find.text);
    final cardRects = [
      for (final tier in tiers)
        tester.getRect(
          find.ancestor(of: tier, matching: find.byType(OutlinedButton)),
        ),
    ];
    expect(cardRects.map((rect) => rect.top).toSet(), hasLength(1));
    expect(cardRects.map((rect) => rect.height).toSet(), hasLength(1));
    for (final price in ['¥6/月', '¥12/月', '¥25/月']) {
      expect(find.text(price), findsOneWidget);
    }
    expect(
      [
        '¥6/月',
        '¥12/月',
        '¥25/月',
      ].map((price) => tester.getTopLeft(find.text(price)).dy).toSet(),
      hasLength(1),
    );
    await tester.tap(find.text('年付省 32%'));
    await tester.pumpAndSettle();
    for (final price in ['¥49/年', '¥99/年', '¥199/年']) {
      expect(find.text(price), findsOneWidget);
    }
  });

  testWidgets('claims a trial and switches to the live usage view', (
    tester,
  ) async {
    final controller = _Controller();
    await _pump(tester, controller);
    final claim = find.text('免费开启 3 天试用（300 次联想 + 20 次润色）');
    expect(claim, findsOneWidget);
    await tester.tap(claim);
    await tester.pumpAndSettle();
    expect(controller.claims, 1);
    expect(find.text('试用中 · 剩余 2 天'), findsOneWidget);
    expect(find.text('今日可用'), findsOneWidget);
    expect(find.text('总量剩余'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);

    await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('今日可用明细'), findsOneWidget);
    expect(find.text('总量剩余明细'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNWidgets(4));
    expect(find.bySemanticsLabel('试用总量联想剩余 6000 / 6000'), findsOneWidget);
  });

  testWidgets(
    'shows today and total summary by default and expands to two detail sections',
    (tester) async {
      await _pump(tester, _Controller(status: 'ACTIVE'));
      expect(find.text('Pro · 已订阅'), findsOneWidget);
      final today = find.text('今日可用');
      final total = find.text('总量剩余');
      expect(today, findsOneWidget);
      expect(total, findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);

      final desktop = tester.getTopLeft(today);
      final adjacent = tester.getTopLeft(total);
      expect(adjacent.dy, desktop.dy);
      expect(adjacent.dx, greaterThan(desktop.dx));

      await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsNWidgets(4));
      expect(find.textContaining('今日联想额度已用完'), findsOneWidget);
      expect(find.textContaining('本月润色额度已用完'), findsOneWidget);

      tester.view.physicalSize = const Size(320, 620);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(today).dx, tester.getTopLeft(total).dx);
      expect(
        tester.getTopLeft(total).dy,
        greaterThan(tester.getBottomLeft(today).dy),
      );
      expect(tester.takeException(), isNull);
    },
  );

  test('billing channel requires the corresponding platform', () {
    expect(
      BillingChannel.resolve('direct', isIos: true, isAndroid: false),
      BillingChannel.direct,
    );
    expect(
      BillingChannel.resolve('app_store', isIos: true, isAndroid: false),
      BillingChannel.appStore,
    );
    expect(
      BillingChannel.resolve('app_store', isIos: false, isAndroid: true),
      BillingChannel.direct,
    );
    expect(
      BillingChannel.resolve('google_play', isIos: false, isAndroid: true),
      BillingChannel.googlePlay,
    );
    expect(
      BillingChannel.resolve('google_play', isIos: true, isAndroid: false),
      BillingChannel.direct,
    );
  });

  for (final (channel, provider, accountArgument, accountToken, finish, label)
      in [
        (
          BillingChannel.appStore,
          'apple',
          'appAccountToken',
          'apple-account',
          'finishTransaction',
          '通过 App Store 购买',
        ),
        (
          BillingChannel.googlePlay,
          'google',
          'obfuscatedAccountId',
          'play-account',
          'acknowledgePurchase',
          '通过 Google Play 购买',
        ),
      ]) {
    testWidgets('renders $channel controls without third-party payments or auto-renewal', (
      tester,
    ) async {
      final controller = _Controller(
        channel: channel,
        platform: channel == BillingChannel.appStore
            ? BridgePlatform.ios
            : BridgePlatform.android,
      );
      final messenger = tester.binding.defaultBinaryMessenger;
      final native = MethodChannel('keytao/billing/$provider');
      final product = '$provider.pro_monthly';
      final transaction = {
        'status': 'purchased',
        'productId': product,
        if (provider == 'apple') ...{
          'transactionId': '1',
          'signedTransaction': 'receipt',
        } else
          'purchaseToken': 'receipt',
      };
      messenger.setMockMethodCallHandler(native, (call) async {
        switch (call.method) {
          case 'loadProducts':
            expect(call.arguments['productIds'], contains(product));
            return [
              {'productId': product, 'price': 'US\$4.99'},
            ];
          case 'purchase':
            expect(call.arguments[accountArgument], accountToken);
            expect(call.arguments['productId'], product);
            return transaction;
          case 'restorePurchases':
            return [transaction];
          default:
            expect(call.method, finish);
            controller.billingEvents.add(finish);
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(native, null));
      tester.view.padding = const FakeViewPadding(top: 47, bottom: 34);
      addTearDown(tester.view.resetPadding);
      await _pump(tester, controller, size: const Size(390, 844));
      final lite = tester.getTopLeft(find.text('轻享版 Lite'));
      final pro = tester.getTopLeft(find.text('专业版 Pro'));
      expect(lite.dx, pro.dx);
      expect(pro.dy, greaterThan(lite.dy));
      expect(find.text(label), findsOneWidget);
      expect(find.text('一次性购买，不自动续费；用量或周期用完即停，按需再买。'), findsOneWidget);
      expect(find.text('管理订阅'), findsNothing);
      expect(find.textContaining('自动续订'), findsNothing);
      expect(find.text('恢复购买'), findsOneWidget);
      for (final method in [
        '查看购买方式',
        '当前无在线购买方式。',
        '微信支付',
        '支付宝',
        '爱发电',
        '人工收款码',
        '兑换码激活',
      ]) {
        expect(find.text(method), findsNothing);
      }
      expect(find.text('US\$4.99'), findsOneWidget);
      final buy = find.text(label);
      final restore = find.text('恢复购买');
      controller.failVerification = true;
      await tester.ensureVisible(buy);
      await tester.tap(buy);
      await tester.pumpAndSettle();
      final verified = '$provider:receipt:pro_monthly';
      expect(controller.billingEvents, [verified]);
      controller.failVerification = false;
      await tester.tap(buy);
      await tester.pumpAndSettle();
      expect(controller.billingEvents, [verified, verified, finish]);
      await tester.ensureVisible(restore);
      await tester.tap(restore);
      await tester.pumpAndSettle();
      expect(controller.billingEvents, [
        verified,
        verified,
        finish,
        verified,
        finish,
      ]);
    });
  }

  testWidgets('direct channel links to web billing and redeems a code', (
    tester,
  ) async {
    final controller = _Controller()..redeemPending = Completer<void>();
    await _pump(tester, controller);
    for (final legacy in ['微信支付', '支付宝', '爱发电', '人工收款码']) {
      expect(find.text(legacy), findsNothing);
    }
    expect(find.text('前往网页升级与管理'), findsOneWidget);
    expect(find.text('查看我的订单'), findsOneWidget);
    await tester.tap(find.text('前往网页升级与管理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看我的订单'));
    await tester.pumpAndSettle();
    expect(controller.openedUrls, [
      'https://keytao.rea.ink/billing?from=app&tier=pro&cycle=monthly',
      'https://keytao.rea.ink/billing?from=app&tier=pro&cycle=monthly#orders',
    ]);
    final entry = find.text('兑换码激活');
    final field = find.byType(TextField);
    final confirm = find.text('确认兑换');
    expect(field, findsNothing);
    final entryTop = tester.getTopLeft(entry).dy;
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
    expect(tester.getCenter(field).dy, closeTo(entryTop, 24));
    expect(find.text('收起兑换码'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('请输入兑换码。'), findsOneWidget);
    expect(controller.redemptionRequests, 0);

    await tester.enterText(field, ' KEYTAO-TRIAL ');
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.tap(confirm);
    expect(controller.redemptionRequests, 1);
    expect(controller.redeemedCode, 'KEYTAO-TRIAL');
    controller.redeemPending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('兑换成功。'), findsOneWidget);
    expect(find.text('Pro · 已订阅'), findsOneWidget);
  });

  testWidgets('direct channels gate redemption independently while linking to web', (
    tester,
  ) async {
    final channels = <String, Object?>{'redeemCode': true};
    final controller = _Controller(
      channels: channels,
      platform: BridgePlatform.android,
    );
    await _pump(tester, controller, size: const Size(320, 620));
    final webManage = find.text('前往网页升级与管理');
    final redeem = find.text('兑换码激活');
    expect(webManage, findsOneWidget);
    await tester.ensureVisible(redeem);
    await tester.tap(redeem);
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 250);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('确认兑换'));
    expect(find.text('确认兑换').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    channels['redeemCode'] = false;
    controller.setStatus('NONE');
    controller.notifyListeners();
    await tester.pumpAndSettle();
    expect(webManage, findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(redeem, findsNothing);
  });

  test('IME deep link queues exactly one subscription dialog', () {
    final controller = _Controller();
    addTearDown(controller.dispose);
    for (final (query, reason) in [
      ('', AiSubscriptionEntryReason.general),
      ('?reason=TRIAL_EXHAUSTED', AiSubscriptionEntryReason.trialExhausted),
      ('?reason=TRIAL_EXPIRED', AiSubscriptionEntryReason.trialExpired),
      (
        '?reason=DAILY_QUOTA_EXCEEDED',
        AiSubscriptionEntryReason.dailyQuotaExceeded,
      ),
      (
        '?reason=MONTHLY_QUOTA_EXCEEDED',
        AiSubscriptionEntryReason.monthlyQuotaExceeded,
      ),
      (
        '?reason=SUBSCRIPTION_REQUIRED',
        AiSubscriptionEntryReason.subscriptionRequired,
      ),
    ]) {
      expect(
        controller.handleLuaActionUrl('keytao://ime/ai-subscribe$query'),
        isTrue,
      );
      expect(controller.takeAiSubscriptionRequest(), reason);
      expect(controller.takeAiSubscriptionRequest(), isNull);
    }
  });

  testWidgets(
    'dedicated AI tab shows login prompt when signed out and hides macOS accessibility on iOS',
    (tester) async {
      final controller = _Controller(platform: BridgePlatform.ios)
        ..accountUser = null
        ..aiEntitlement = null
        ..cloudPredictionSettings = const CloudPredictionSettingsDto(
          enabled: false,
          composing: true,
          trigger: CloudPredictionTriggerDto.auto,
          delayMs: 250,
          digitSelect: false,
          contextChars: 24,
        );
      await _pump(
        tester,
        controller,
        size: const Size(390, 1400),
        body: AiPage(controller: controller),
      );
      expect(find.text('KeyTao AI 智能服务'), findsOneWidget);
      expect(find.text('请先登录 KeyTao 账号以开启云端联想'), findsOneWidget);
      expect(find.text('前往登录'), findsOneWidget);
      expect(find.text('授予辅助功能权限'), findsNothing);
      expect(find.text('练习输入'), findsOneWidget);

      await tester.ensureVisible(find.text('AI 使用引导'));
      await tester.pump();
      await tester.tap(find.text('AI 使用引导'));
      await tester.pumpAndSettle();
      expect(find.text('练习输入'), findsNothing);

      await tester.tap(find.text('AI 使用引导'));
      await tester.pumpAndSettle();
      expect(find.text('练习输入'), findsOneWidget);
    },
  );

  testWidgets(
    'dedicated AI tab shows one-time quota details on Windows even when trial is still claimable',
    (tester) async {
      final controller = _Controller(
        platform: BridgePlatform.windows,
        status: 'NONE',
      )..activateOnRefresh = false;
      controller.aiEntitlement = AiEntitlementState(
        jsonEncode({
          'status': 'NONE',
          'canClaimTrial': true,
          'hasUsedTrial': false,
          'trialExpired': false,
          'trialDays': 3,
          'trialPredictTotal': 300,
          'trialTransformTotal': 20,
          'daysRemaining': 0,
          'plans': controller.aiEntitlement!.plans,
          'channels': controller.channels,
          'usage': {
            'remaining': {
              'dailyPredict': 0,
              'dailyTransform': 0,
              'monthlyPredict': 0,
              'monthlyTransform': 0,
            },
            'limits': {
              'dailyPredict': 0,
              'dailyTransform': 0,
              'monthlyPredict': 0,
              'monthlyTransform': 0,
            },
            'bonus': {
              'predict': 180,
              'transform': 12,
              'predictUsed': 120,
              'transformUsed': 8,
              'predictTotal': 300,
              'transformTotal': 20,
            },
          },
        }),
      );
      await _pump(
        tester,
        controller,
        size: const Size(900, 900),
        body: AiPage(controller: controller),
      );
      expect(find.text('KeyTao AI 智能服务'), findsOneWidget);
      expect(find.text('额度包'), findsOneWidget);
      expect(find.text('今日可用'), findsOneWidget);
      expect(find.text('总量剩余'), findsOneWidget);
      expect(find.bySemanticsLabel('今日可用云端联想 180 次'), findsOneWidget);
      expect(find.bySemanticsLabel('总量剩余云端联想 180 次'), findsOneWidget);
      expect(find.bySemanticsLabel('今日可用润色与翻译 12 次'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('今日可用明细'), findsOneWidget);
      expect(find.text('总量剩余明细'), findsOneWidget);
      expect(find.text('单次包 剩 180（已用 120）'), findsNWidgets(2));
      expect(find.text('单次包 剩 12（已用 8）'), findsNWidgets(2));
    },
  );

  testWidgets(
    'shows prior 3-day trial notice and bonus quota when not actively subscribed',
    (tester) async {
      final controller = _Controller(status: 'NONE')..activateOnRefresh = false;
      controller.aiEntitlement = AiEntitlementState(
        jsonEncode({
          'status': 'NONE',
          'canClaimTrial': false,
          'hasUsedTrial': true,
          'trialExpired': false,
          'trialDays': 3,
          'trialPredictTotal': 300,
          'trialTransformTotal': 20,
          'daysRemaining': 0,
          'plans': controller.aiEntitlement!.plans,
          'channels': controller.channels,
          'usage': {
            'remaining': {
              'dailyPredict': 0,
              'dailyTransform': 0,
              'monthlyPredict': 0,
              'monthlyTransform': 0,
            },
            'limits': {
              'dailyPredict': 0,
              'dailyTransform': 0,
              'monthlyPredict': 0,
              'monthlyTransform': 0,
            },
            'bonus': {
              'predict': 260,
              'transform': 15,
              'predictUsed': 40,
              'transformUsed': 5,
              'predictTotal': 300,
              'transformTotal': 20,
            },
          },
        }),
      );
      await _pump(
        tester,
        controller,
        body: Column(
          children: [
            AiCurrentPlanCard(controller: controller),
            Expanded(child: AiSubscriptionDialog(controller: controller)),
          ],
        ),
      );
      expect(find.text('额度包'), findsOneWidget);
      expect(find.text('当前账号尚未开通 AI 服务（已试用过 3 天）'), findsOneWidget);
      expect(find.text('今日可用'), findsOneWidget);
      expect(find.text('总量剩余'), findsOneWidget);
      expect(find.bySemanticsLabel('今日可用云端联想 260 次'), findsOneWidget);
      expect(find.bySemanticsLabel('总量剩余润色与翻译 15 次'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('今日可用明细'), findsOneWidget);
      expect(find.text('总量剩余明细'), findsOneWidget);
      expect(find.text('单次包 剩 260（已用 40）'), findsNWidgets(2));
      expect(find.text('单次包 剩 15（已用 5）'), findsNWidgets(2));
    },
  );

  testWidgets('AiSetupGuide checks off step 3 when accessibility is effective', (
    tester,
  ) async {
    final controller = _Controller(status: 'ACTIVE')
      ..cloudPredictionSettings = const CloudPredictionSettingsDto(
        enabled: true,
        composing: true,
        trigger: CloudPredictionTriggerDto.auto,
        delayMs: 250,
        digitSelect: false,
        contextChars: 24,
      );
    ValueChanged<bool>? notifyEffective;
    await _pump(
      tester,
      controller,
      body: SingleChildScrollView(
        child: AiSetupGuide(
          controller: controller,
          enablePrediction: null,
          accessibilityBuilder: (onEffectiveChanged) {
            notifyEffective = onEffectiveChanged;
            return const Text('mock-accessibility-card');
          },
        ),
      ),
    );
    expect(find.text('3'), findsOneWidget);
    expect(find.text('授予辅助功能权限'), findsOneWidget);
    expect(find.text('已完成 2 / 3'), findsOneWidget);

    notifyEffective!(true);
    await tester.pumpAndSettle();

    expect(find.text('3'), findsNothing);
    expect(find.text('已授予辅助功能权限'), findsOneWidget);
    expect(find.text('核心配置已就绪'), findsOneWidget);
  });

  testWidgets('AiFeatureShowcase lists PC-specific demos on desktop and Mobile-specific demos on mobile', (
    tester,
  ) async {
    final desktop = _Controller(platform: BridgePlatform.macOs, status: 'ACTIVE');
    await _pump(
      tester,
      desktop,
      size: const Size(1024, 1400),
      body: AiPage(controller: desktop),
    );
    expect(find.text('AI 功能介绍与动态演示'), findsOneWidget);
    expect(find.text('PC 端功能一览'), findsOneWidget);
    expect(find.text('云端联想与续写'), findsOneWidget);
    expect(find.text('AI 错字修复（原地纠错）'), findsOneWidget);
    expect(find.text('输入中预编辑纠错与英文纠偏'), findsOneWidget);
    expect(find.text('AI 润色与翻译 · 边输边译 / 边输边润色'), findsOneWidget);
    expect(find.text('边输边译 / 边输边润色'), findsNothing);

    await tester.ensureVisible(find.byKey(const ValueKey('demo-step-desktop-predict-1')));
    await tester.tap(find.byKey(const ValueKey('demo-step-desktop-predict-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-sparkle-loading')), findsOneWidget);
    expect(find.text('联想中…'), findsNothing);

    final mobile = _Controller(platform: BridgePlatform.android, status: 'ACTIVE');
    await _pump(
      tester,
      mobile,
      size: const Size(420, 1800),
      body: AiPage(controller: mobile),
    );
    expect(find.text('移动端功能一览'), findsOneWidget);
    expect(find.text('边输边译 / 边输边润色'), findsOneWidget);
    expect(find.text('AI 润色与翻译'), findsOneWidget);
    expect(find.text('云端智能联想'), findsOneWidget);
    expect(find.text('AI 错字修复'), findsOneWidget);
    expect(find.text('AI 润色与翻译 · 边输边译 / 边输边润色'), findsNothing);
  });

  testWidgets('ai-assistant URL launches workbench in requested live mode', (
    tester,
  ) async {
    final desktop = _Controller(platform: BridgePlatform.windows, status: 'ACTIVE');
    expect(
      desktop.handleLuaActionUrl('keytao://ime/ai-assistant?mode=translate&live=1'),
      isTrue,
    );
    expect(desktop.aiWorkbenchRequest?.translate, isTrue);
    expect(desktop.aiWorkbenchRequest?.live, isTrue);

    await _pump(
      tester,
      desktop,
      size: const Size(1024, 1400),
      body: AiPage(controller: desktop),
    );
    expect(find.byKey(const ValueKey('ai-transform-workbench')), findsOneWidget);
    expect(find.text('立即翻译'), findsOneWidget);
    expect(find.text('英语 EN'), findsOneWidget);
  });

  testWidgets('AiPage displays upgrade banner when server flags clientCompatibility.upgradeRequired', (
    tester,
  ) async {
    final controller = _Controller(platform: BridgePlatform.macOs, status: 'ACTIVE');
    controller.aiEntitlement = AiEntitlementState(
      jsonEncode({
        ...controller.aiEntitlement!.data,
        'clientCompatibility': {
          'minPredictProtocol': 2,
          'latestPredictProtocol': 2,
          'minClientVersion': '3.1.0',
          'upgradeRequired': true,
          'upgradeMessage': 'AI 接口已升级，请更新至 KeyTao 3.1.0 及以上版本。',
        },
      }),
    );
    await _pump(
      tester,
      controller,
      size: const Size(900, 900),
      body: AiPage(controller: controller),
    );
    expect(find.text('AI 接口已升级，请更新至 KeyTao 3.1.0 及以上版本。'), findsOneWidget);
    expect(find.text('前往下载新版'), findsOneWidget);
  });

  testWidgets('AiPage displays count-only input volume and AI adoption rate card', (
    tester,
  ) async {
    final controller = _Controller(platform: BridgePlatform.macOs, status: 'ACTIVE');
    controller.aiEntitlement = AiEntitlementState(
      jsonEncode({
        ...controller.aiEntitlement!.data,
        'adoption': {
          'today': {
            'wordCommits': 40,
            'spaceWordCommits': 30,
            'tabWordCommits': 10,
            'aiShownCount': 20,
            'aiAcceptedCount': 8,
            'aiAcceptedTabCount': 6,
            'aiAcceptedSpaceCount': 1,
            'aiAcceptedOtherCount': 1,
            'aiCorrectionShownCount': 2,
            'aiCorrectionAcceptedCount': 1,
            'adoptionRate': 0.4,
            'correctionAdoptionRate': 0.5,
            'aiContributionRate': 0.2,
          },
          'month': {
            'wordCommits': 120,
            'spaceWordCommits': 90,
            'tabWordCommits': 30,
            'aiShownCount': 50,
            'aiAcceptedCount': 20,
            'aiAcceptedTabCount': 15,
            'aiAcceptedSpaceCount': 3,
            'aiAcceptedOtherCount': 2,
            'aiCorrectionShownCount': 4,
            'aiCorrectionAcceptedCount': 2,
            'adoptionRate': 0.4,
            'correctionAdoptionRate': 0.5,
            'aiContributionRate': 0.1667,
          },
          'total': {
            'wordCommits': 200,
            'spaceWordCommits': 150,
            'tabWordCommits': 50,
            'aiShownCount': 80,
            'aiAcceptedCount': 28,
            'aiAcceptedTabCount': 22,
            'aiAcceptedSpaceCount': 4,
            'aiAcceptedOtherCount': 2,
            'aiCorrectionShownCount': 5,
            'aiCorrectionAcceptedCount': 3,
            'adoptionRate': 0.35,
            'correctionAdoptionRate': 0.6,
            'aiContributionRate': 0.14,
          },
        },
      }),
    );
    await _pump(
      tester,
      controller,
      size: const Size(900, 900),
      body: AiPage(controller: controller),
    );
    expect(find.text('输入统计与 AI 采用率'), findsOneWidget);
    expect(find.text('35.0%'), findsOneWidget);
    expect(find.text('200 词'), findsOneWidget);
    expect(find.text('空格 150 · Tab 50'), findsOneWidget);
    expect(find.text('仅统计选词与采用次数，绝不记录或上传任何输入词条内容。'), findsOneWidget);
  });

  testWidgets('AppShell shows global AI quota exhaustion banner and tab badge', (
    tester,
  ) async {
    final controller = _Controller(
      platform: BridgePlatform.ios,
      status: 'ACTIVE',
    );
    await _pump(
      tester,
      controller,
      size: const Size(420, 840),
      body: AppShell(controller: controller),
    );
    expect(find.byKey(const ValueKey('ai-quota-exhausted-banner')), findsOneWidget);
    expect(find.byKey(const ValueKey('ai-quota-exhausted-indicator')), findsOneWidget);
    expect(find.text('本月 AI 额度已用完'), findsOneWidget);

    // Switching to AI tab hides the global duplicate banner while keeping the tab indicator.
    controller.selectPage(AppPage.ai);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-quota-exhausted-banner')), findsNothing);
    expect(find.byKey(const ValueKey('ai-quota-exhausted-indicator')), findsOneWidget);
    expect(find.text('本月 AI 额度已用完'), findsOneWidget);

    // Dismissing on another tab hides the banner for the session until quota recovers.
    controller.selectPage(AppPage.input);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-quota-exhausted-banner')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-quota-banner-dismiss')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ai-quota-exhausted-banner')), findsNothing);
    expect(find.byKey(const ValueKey('ai-quota-exhausted-indicator')), findsOneWidget);
  });

  testWidgets(
    'AiPage hard-stops workbench and prediction toggle when quota is exhausted and unlocks when quota is available',
    (tester) async {
      final controller = _Controller(
        platform: BridgePlatform.macOs,
        status: 'ACTIVE',
      )
        ..activateOnRefresh = false
        ..cloudPredictionSettings = const CloudPredictionSettingsDto(
          enabled: false,
          composing: true,
          trigger: CloudPredictionTriggerDto.auto,
          delayMs: 250,
          digitSelect: false,
          contextChars: 24,
        );
      await _pump(
        tester,
        controller,
        size: const Size(1024, 1400),
        body: AiPage(controller: controller),
      );
      expect(find.byKey(const ValueKey('ai-workbench-quota-blocked')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-predict-quota-blocked')), findsOneWidget);
      expect(find.text('本月润色与翻译额度已用完'), findsOneWidget);

      // Submit action button must be disabled when transform quota is 0.
      final submitButton = tester.widget<ActionButton>(
        find.ancestor(
          of: find.text('立即润色'),
          matching: find.byType(ActionButton),
        ),
      );
      expect(submitButton.onPress, isNull);

      // runAiTransform also hard-stops locally without sending a network request.
      final blockedOutcome = await controller.runAiTransform(
        text: '测试内容',
        translate: false,
        style: 'natural',
        targetLang: 'en',
      );
      expect(blockedOutcome.result, isNull);
      expect(
        blockedOutcome.subscriptionReason,
        AiSubscriptionEntryReason.monthlyQuotaExceeded,
      );

      // Once quota becomes available (e.g., via bonus pack), both workbench and prediction switch unlock.
      controller.aiEntitlement = AiEntitlementState(
        jsonEncode({
          ...controller.aiEntitlement!.data,
          'usage': {
            'remaining': {
              'dailyPredict': 100,
              'dailyTransform': 10,
              'monthlyPredict': 1000,
              'monthlyTransform': 100,
            },
            'limits': {
              'dailyPredict': 300,
              'dailyTransform': 20,
              'monthlyPredict': 6000,
              'monthlyTransform': 300,
            },
            'bonus': {'predict': 0, 'transform': 0},
          },
        }),
      );
      controller.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ai-workbench-quota-blocked')), findsNothing);
      expect(find.byKey(const ValueKey('ai-predict-quota-blocked')), findsNothing);
      final enabledSubmit = tester.widget<ActionButton>(
        find.ancestor(
          of: find.text('立即润色'),
          matching: find.byType(ActionButton),
        ),
      );
      expect(enabledSubmit.onPress, isNotNull);
    },
  );
}
