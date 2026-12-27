import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/account/login.dart';
import 'package:keytao/src/ui/features/ai/ai_page.dart';
import 'package:keytao/src/ui/features/ai/plan_billing_state.dart'
    show aiBillingPurchaseTimeout;
import 'package:keytao/src/ui/features/ai/plans.dart';
import 'package:keytao/src/ui/features/onboarding/ai_setup_guide.dart';
import 'package:keytao/src/ui/shell.dart';
import 'package:keytao/src/ui/shell_frame.dart' show LeaveGuard;
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'screenshots/shots.dart' show loadShotFonts;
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
  Completer<void>? claimPending;
  String? claimError;
  Completer<void>? redeemPending;
  String? redeemError;
  Completer<void>? verifyPending;
  String? verifyError;
  Future<void> Function(String jws, String plan)? onVerifyApple;
  Future<void> Function(String token, String product, String plan)?
  onVerifyGoogle;
  bool loginSucceeds = true;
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
    if (onVerifyApple case final hook?) {
      await hook(jws, plan);
      return;
    }
    if (verifyPending case final pending?) await pending.future;
    if (failVerification) {
      throw StateError(verifyError ?? 'verification failed');
    }
  }

  @override
  Future<void> verifyGooglePurchase(
    String token,
    String product,
    String plan,
  ) async {
    billingEvents.add('google:$token:$plan');
    if (onVerifyGoogle case final hook?) {
      await hook(token, product, plan);
      return;
    }
    if (verifyPending case final pending?) await pending.future;
    if (failVerification) {
      throw StateError(verifyError ?? 'verification failed');
    }
  }

  String storeTokenFor(int accountId, {required bool apple}) {
    final base = apple ? 'apple-account' : 'play-account';
    return accountId == 1 ? base : '$base-$accountId';
  }

  void setStatus(String status, {bool allExhausted = false}) {
    final quotas = {
      'dailyPredict': 300,
      'dailyTransform': 20,
      'monthlyPredict': 6000,
      'monthlyTransform': 300,
    };
    final id = accountUser?.id ?? 1;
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
          'apple': storeTokenFor(id, apple: true),
          'google': storeTokenFor(id, apple: false),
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
          'remaining': allExhausted
              ? {
                  'dailyPredict': 0,
                  'dailyTransform': 0,
                  'monthlyPredict': 0,
                  'monthlyTransform': 0,
                }
              : {...quotas, 'dailyPredict': 0, 'monthlyTransform': 0},
          'limits': quotas,
          'bonus': {'predict': 0, 'transform': 0},
        },
      }),
    );
  }

  @override
  BillingChannel get billingChannel => channel;

  @override
  Future<bool> login(String username, String password) async {
    if (!loginSucceeds) {
      accountError = '用户名或密码错误。';
      notifyListeners();
      return false;
    }
    accountUser = AccountUserDto(id: 99, nickname: username);
    setStatus('NONE');
    notifyListeners();
    return true;
  }

  @override
  Future<bool> claimAiTrial() async {
    claims++;
    if (claimPending case final pending?) await pending.future;
    if (claimError case final err?) throw StateError(err);
    setStatus('TRIAL');
    notifyListeners();
    return true;
  }

  @override
  Future<void> redeemAiCode(String code) async {
    redemptionRequests++;
    redeemedCode = code;
    if (redeemPending case final pending?) await pending.future;
    if (redeemError case final err?) throw StateError(err);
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
    if (accountUser == null) return;
    if (activateOnRefresh) setStatus('ACTIVE');
    notifyListeners();
  }
}

Future<void> _pump(
  WidgetTester tester,
  ViewController controller, {
  AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
  Widget? body,
  Size size = const Size(960, 1120),
  UiColorSchemeDto scheme = UiColorSchemeDto.light,
  double textScale = 1.0,
  bool reducedMotion = false,
  bool settle = true,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  if (textScale != 1.0) {
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  }
  if (reducedMotion) {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(
      tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
    );
  }
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      scheme: scheme,
      home: Scaffold(body: body ?? const SizedBox.expand()),
    ),
  );
  if (body == null) {
    final hostContext = tester.element(find.byType(Scaffold).first);
    unawaited(showAiSubscriptionDialog(hostContext, controller, reason: reason));
    addTearDown(() async {
      final dialogs = find.byType(DialogPane);
      if (dialogs.evaluate().isNotEmpty) {
        Navigator.of(tester.element(dialogs.first)).pop();
        await tester.pumpAndSettle();
      }
    });
  }
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
  }
}

Future<void> _closeDialog(WidgetTester tester) async {
  final dialogs = find.byType(DialogPane);
  if (dialogs.evaluate().isEmpty) return;
  Navigator.of(tester.element(dialogs.first)).pop();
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
      final ctrl = _Controller(status: status)
        ..activateOnRefresh = false
        ..setStatus(status, allExhausted: true);
      await _pump(tester, ctrl, reason: reason);
      expect(find.text(title), findsOneWidget);
    });
  }

  testWidgets('我的 opens subscription from 升级额度 without stacking dialogs', (
    tester,
  ) async {
    final controller = _Controller(status: 'ACTIVE');
    await _pump(tester, controller, body: AppShell(controller: controller));
    await tester.tap(
      find.descendant(
        of: find
            .ancestor(
              of: find.byKey(const ValueKey('open-logs')),
              matching: find.byType(Column),
            )
            .first,
        matching: find.bySemanticsLabel('我的'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('当前计划'), findsOneWidget);
    expect(find.text('专业版 Pro'), findsOneWidget);
    expect(find.byType(AiSubscriptionDialog), findsNothing);
    await tester.tap(
      find.descendant(
        of: find.byType(DialogPane),
        matching: find.text('升级额度'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    expect(find.byType(DialogPane), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(DialogPane),
        matching: find.text('我的'),
      ),
      findsNothing,
    );
    await tester.tap(
      find.descendant(
        of: find.byType(AiSubscriptionDialog),
        matching: find.bySemanticsLabel('关闭'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DialogPane), findsNothing);
  });

  testWidgets('dedicated AI tab offers a free plan and direct trial claim', (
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
    expect(controller.claims, 1);
    expect(find.text('试用中 · 剩 2 天'), findsOneWidget);
    await tester.tap(find.text('升级额度'));
    await tester.pumpAndSettle();
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    await _closeDialog(tester);
  });

  testWidgets('compares all three tiers and updates yearly prices', (
    tester,
  ) async {
    await _pump(tester, _Controller(), size: const Size(960, 720));
    final cards = [
      for (final tier in ['lite', 'pro', 'max'])
        tester.getRect(find.byKey(ValueKey('ai-plan-$tier'))),
    ];
    expect(cards.map((rect) => rect.top).toSet(), hasLength(1));
    expect(cards.map((rect) => rect.height).toSet(), hasLength(1));
    for (final price in ['¥6', '¥12', '¥25']) {
      expect(find.text(price), findsOneWidget);
    }
    expect(find.text('/月'), findsNWidgets(3));
    expect(
      [
        '¥6',
        '¥12',
        '¥25',
      ].map((price) => tester.getTopLeft(find.text(price)).dy).toSet(),
      hasLength(1),
    );
    await tester.tap(find.bySemanticsLabel('年付'));
    await tester.pumpAndSettle();
    for (final price in ['¥49', '¥99', '¥199']) {
      expect(find.text(price), findsOneWidget);
    }
    expect(find.text('/年'), findsNWidgets(3));
    for (final save in ['省 32%', '省 31%', '省 34%']) {
      expect(find.text(save), findsOneWidget);
    }
  });

  testWidgets('claims a trial and switches to the live usage view', (
    tester,
  ) async {
    final controller = _Controller()..activateOnRefresh = false;
    await _pump(tester, controller);
    expect(find.text('免费开启 3 天试用'), findsOneWidget);
    expect(find.text('300 次联想 + 20 次润色'), findsOneWidget);
    await tester.tap(find.text('开启试用'));
    await tester.pumpAndSettle();
    expect(controller.claims, 1);
    expect(find.text('试用中 · 剩余 2 天'), findsOneWidget);
    expect(find.text('今日可用'), findsOneWidget);
    expect(find.text('总量剩余'), findsOneWidget);
    expect(find.textContaining('试用总量 剩'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('收起明细'), findsOneWidget);
    expect(find.text('试用总量 剩 6,000 / 6,000（已用 0）'), findsOneWidget);
    expect(
      find.bySemanticsLabel(RegExp('试用总量联想剩余 6000 / 6000')),
      findsOneWidget,
    );
  });

  testWidgets(
    'shows today and total summary by default and expands to inline breakdown',
    (tester) async {
      await _pump(tester, _Controller(status: 'ACTIVE'));
      expect(find.text('专业版 Pro · 已订阅'), findsOneWidget);
      final today = find.text('今日可用');
      final total = find.text('总量剩余');
      expect(today, findsOneWidget);
      expect(total, findsOneWidget);
      expect(find.textContaining('本月计划 剩'), findsNothing);

      final desktop = tester.getTopLeft(today);
      final adjacent = tester.getTopLeft(total);
      expect(adjacent.dy, desktop.dy);
      expect(adjacent.dx, greaterThan(desktop.dx));

      await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
      await tester.pumpAndSettle();
      expect(find.textContaining('本月计划 剩'), findsNWidgets(2));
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
      final restoreTransaction = {
        'status': 'purchased',
        'productId': product,
        if (provider == 'apple') ...{
          'transactionId': '2',
          'signedTransaction': 'receipt',
        } else
          'purchaseToken': 'receipt-restore',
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
            return [transaction, restoreTransaction];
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
        '前往网页升级与管理',
        '查看我的订单',
        '¥6',
        '¥12',
        '¥25',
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
      final verifiedRestore = provider == 'apple'
          ? verified
          : '$provider:receipt-restore:pro_monthly';
      await tester.ensureVisible(restore);
      await tester.tap(restore);
      await tester.pumpAndSettle();
      // Already-finished purchase transaction is never verified again; only the unfinished restore transaction is verified & finished.
      expect(controller.billingEvents, [
        verified,
        verified,
        finish,
        verifiedRestore,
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
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
    expect(find.text('收起兑换码'), findsOneWidget);
    // Tab from the field to 确认兑换 and verify keyboard activation works,
    // and Space toggles 收起兑换码 when focused.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(find.text('请输入兑换码。'), findsOneWidget);
    Focus.of(tester.element(find.text('收起兑换码'))).requestFocus();
    await tester.pump();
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
    await tester.pump();
    await tester.tap(confirm);
    await tester.pump();
    await tester.tap(confirm);
    expect(controller.redemptionRequests, 1);
    expect(controller.redeemedCode, 'KEYTAO-TRIAL');
    controller.redeemPending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('兑换成功。'), findsOneWidget);
    expect(find.text('专业版 Pro · 已订阅'), findsOneWidget);
    expect(field, findsNothing);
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
        settle: false,
      );
      expect(find.text('AI 智能服务'), findsOneWidget);
      expect(find.text('请先登录 KeyTao 账号以开启云端联想'), findsOneWidget);
      expect(find.text('去登录'), findsOneWidget);
      expect(find.text('授予辅助功能权限'), findsNothing);
      expect(
        find.text('在这里输入一句话，然后试用 AI 润色或翻译'),
        findsOneWidget,
      );

      await tester.ensureVisible(find.text('AI 使用引导'));
      await tester.pump();
      await tester.tap(find.text('AI 使用引导'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.text('在这里输入一句话，然后试用 AI 润色或翻译'),
        findsNothing,
      );

      await tester.tap(find.text('AI 使用引导'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.text('在这里输入一句话，然后试用 AI 润色或翻译'),
        findsOneWidget,
      );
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
      expect(find.text('AI 智能服务'), findsOneWidget);
      expect(find.text('额度包'), findsOneWidget);
      expect(find.text('今日可用'), findsOneWidget);
      expect(find.text('总量剩余'), findsOneWidget);
      expect(find.bySemanticsLabel('今日可用云端联想 180 次'), findsOneWidget);
      expect(find.bySemanticsLabel('总量剩余云端联想 180 次'), findsOneWidget);
      expect(find.bySemanticsLabel('今日可用润色与翻译 12 次'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('收起明细'), findsOneWidget);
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
        body: SingleChildScrollView(
          child: AiCurrentPlanCard(controller: controller, showUsage: true),
        ),
      );
      expect(find.text('额度包'), findsOneWidget);
      expect(find.text('当前账号尚未开通 AI 服务（已试用过 3 天）'), findsNothing);
      expect(find.text('今日可用'), findsOneWidget);
      expect(find.text('总量剩余'), findsOneWidget);
      expect(find.bySemanticsLabel('今日可用云端联想 260 次'), findsOneWidget);
      expect(find.bySemanticsLabel('总量剩余润色与翻译 15 次'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('单次包 剩 260（已用 40）'), findsNWidgets(2));
      expect(find.text('单次包 剩 15（已用 5）'), findsNWidgets(2));

      await tester.tap(find.text('订阅'));
      await tester.pumpAndSettle();
      expect(find.byType(AiSubscriptionDialog), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(DialogPane),
          matching: find.text('当前账号尚未开通 AI 服务（已试用过 3 天）'),
        ),
        findsOneWidget,
      );
      await _closeDialog(tester);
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
      settle: false,
    );
    expect(find.text('AI 功能介绍与动态演示'), findsOneWidget);
    expect(find.text('云端联想与续写'), findsAtLeastNWidgets(1));
    expect(find.text('AI 错字修复（原地纠错）'), findsOneWidget);
    expect(find.text('输入中预编辑纠错与英文纠偏'), findsOneWidget);
    expect(find.text('AI 润色与翻译 · 边输边译 / 边输边润色'), findsOneWidget);
    expect(find.text('边输边译 / 边输边润色'), findsNothing);

    await tester.ensureVisible(find.byKey(const ValueKey('demo-step-desktop-predict-1')));
    await tester.pump();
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
      settle: false,
    );
    expect(find.text('边输边译 / 边输边润色'), findsAtLeastNWidgets(1));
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
      settle: false,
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
    expect(
      find.descendant(
        of: find.byType(AiCurrentPlanCard),
        matching: find.text('本月 AI 额度已用完'),
      ),
      findsOneWidget,
    );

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
        settle: false,
      );
      expect(find.byKey(const ValueKey('ai-workbench-quota-blocked')), findsOneWidget);
      expect(find.byKey(const ValueKey('ai-predict-quota-blocked')), findsOneWidget);
      expect(find.text('本月润色与翻译额度已用完'), findsOneWidget);

      // Submit action button must be disabled when transform quota is 0.
      final submitButton = tester.widget<AppButton>(
        find.ancestor(
          of: find.text('立即润色'),
          matching: find.byType(AppButton),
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
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey('ai-workbench-quota-blocked')), findsNothing);
      expect(find.byKey(const ValueKey('ai-predict-quota-blocked')), findsNothing);
      final enabledSubmit = tester.widget<AppButton>(
        find.ancestor(
          of: find.text('立即润色'),
          matching: find.byType(AppButton),
        ),
      );
      expect(enabledSubmit.onPress, isNotNull);
    },
  );

  testWidgets('plan radio group supports keyboard arrow navigation and updates web URL', (
    tester,
  ) async {
    final controller = _Controller(status: 'ACTIVE');
    await _pump(tester, controller, size: const Size(960, 720));

    // Focus the currently selected Pro radio card and move right to Max.
    final proCard = find.byKey(const ValueKey('ai-plan-pro'));
    final proPressable = find.descendant(
      of: proCard,
      matching: find.byType(Pressable),
    );
    final node = tester.widget<Pressable>(proPressable).focusNode!;
    node.requestFocus();
    await tester.pumpAndSettle();
    expect(node.hasPrimaryFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    await tester.tap(find.text('前往网页升级与管理'));
    await tester.pumpAndSettle();
    expect(
      controller.openedUrls.last,
      'https://keytao.rea.ink/billing?from=app&tier=max&cycle=monthly',
    );
  });

  testWidgets(
    'prevents double store purchase across double tap, dialog reopen, and controller rebuild',
    (tester) async {
      final controller = _Controller(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
      );
      final messenger = tester.binding.defaultBinaryMessenger;
      const native = MethodChannel('keytao/billing/apple');
      final product = 'apple.pro_monthly';
      var purchaseCalls = 0;
      final pendingPurchase = Completer<Map<String, dynamic>>();
      messenger.setMockMethodCallHandler(native, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return [
              {'productId': product, 'price': '¥12.00'},
            ];
          case 'purchase':
            purchaseCalls++;
            return pendingPurchase.future;
          case 'finishTransaction':
            controller.billingEvents.add('finishTransaction');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(native, null));

      await _pump(tester, controller, size: const Size(390, 844));
      final buy = find.text('通过 App Store 购买');
      await tester.tap(buy);
      await tester.pump();
      // Double tap while in flight.
      await tester.tap(buy);
      await tester.pump();
      expect(purchaseCalls, 1);

      // Rebuild via controller notification while in flight.
      controller.notifyListeners();
      await tester.pump();
      await tester.tap(buy);
      await tester.pump();
      expect(purchaseCalls, 1);

      // Close and reopen while purchase is still in flight.
      await tester.tap(
      find.descendant(
        of: find.byType(AiSubscriptionDialog),
        matching: find.bySemanticsLabel('关闭'),
      ),
    );
      await tester.pumpAndSettle();
      expect(find.byType(AiSubscriptionDialog), findsNothing);

      final hostContext = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(hostContext, controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AiSubscriptionDialog), findsOneWidget);
      await tester.tap(buy);
      await tester.pump();
      expect(purchaseCalls, 1);

      pendingPurchase.complete({
        'status': 'purchased',
        'productId': product,
        'transactionId': 'tx-1',
        'signedTransaction': 'jws-1',
      });
      await tester.pumpAndSettle();
      expect(controller.billingEvents, [
        'apple:jws-1:pro_monthly',
        'finishTransaction',
      ]);
      expect(find.text('订阅已同步。'), findsOneWidget);
    },
  );

  testWidgets(
    'store dialog handles loading prices, price error retry, pending, cancelled, failure, and empty restore',
    (tester) async {
      final controller = _Controller(
        channel: BillingChannel.googlePlay,
        platform: BridgePlatform.android,
      );
      final messenger = tester.binding.defaultBinaryMessenger;
      const native = MethodChannel('keytao/billing/google');
      final product = 'google.pro_monthly';
      var catalogCalls = 0;
      var failCatalog = true;
      var nextStatus = 'pending';
      final firstLoad = Completer<List<Map<String, String>>>();
      messenger.setMockMethodCallHandler(native, (call) async {
        switch (call.method) {
          case 'loadProducts':
            catalogCalls++;
            if (catalogCalls == 1) return firstLoad.future;
            if (failCatalog) throw PlatformException(code: 'ERR', message: '商店暂时不可用');
            return [
              {'productId': product, 'price': 'US\$1.99'},
            ];
          case 'purchase':
            return {'status': nextStatus, 'productId': product};
          case 'restorePurchases':
            return <Map<String, dynamic>>[];
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(native, null));

      await _pump(tester, controller, size: const Size(390, 844));
      // Loading state shows price placeholder and disabled buy button.
      expect(find.text('获取价格中…'), findsNWidgets(3));
      final buyBtn = find.ancestor(
        of: find.text('通过 Google Play 购买'),
        matching: find.byType(AppButton),
      );
      expect(tester.widget<AppButton>(buyBtn).onPress, isNull);

      // Failing catalog load shows retry button and unavailable price.
      firstLoad.completeError(PlatformException(code: 'ERR', message: '无法连接 Google Play'));
      await tester.pumpAndSettle();
      expect(find.text('暂不可用'), findsNWidgets(3));
      expect(find.text('刷新价格'), findsOneWidget);
      expect(tester.widget<AppButton>(buyBtn).onPress, isNull);

      // Retry loads real price and enables purchase.
      failCatalog = false;
      await tester.tap(find.text('刷新价格'));
      await tester.pumpAndSettle();
      expect(find.text('US\$1.99'), findsOneWidget);
      expect(tester.widget<AppButton>(buyBtn).onPress, isNotNull);

      // Pending status.
      await tester.tap(buyBtn);
      await tester.pumpAndSettle();
      expect(find.text('购买等待确认。'), findsOneWidget);

      // Cancelled status.
      nextStatus = 'cancelled';
      await tester.tap(buyBtn);
      await tester.pumpAndSettle();
      expect(find.text('购买已取消。'), findsOneWidget);

      // Failure status.
      nextStatus = 'failed';
      await tester.tap(buyBtn);
      await tester.pumpAndSettle();
      expect(find.text('应用商店购买失败，请重试。'), findsOneWidget);

      // Empty restore.
      await tester.tap(find.text('恢复购买'));
      await tester.pumpAndSettle();
      expect(find.text('没有可恢复的购买。'), findsOneWidget);
    },
  );

  testWidgets('account switch during store purchase or redeem aborts completion safely', (
    tester,
  ) async {
    // 1) Store purchase account switch guard.
    final storeCtrl = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    const native = MethodChannel('keytao/billing/apple');
    final product = 'apple.pro_monthly';
    final purchaseWait = Completer<Map<String, dynamic>>();
    messenger.setMockMethodCallHandler(native, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': product, 'price': '¥12.00'},
          ];
        case 'purchase':
          return purchaseWait.future;
        case 'finishTransaction':
          storeCtrl.billingEvents.add('finishTransaction');
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));

    await _pump(tester, storeCtrl, size: const Size(390, 844));
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pump();

    // Switch account mid-flight.
    storeCtrl.accountUser = const AccountUserDto(id: 2);
    storeCtrl.notifyListeners();
    await tester.pump();
    purchaseWait.complete({
      'status': 'purchased',
      'productId': product,
      'transactionId': 'tx-switch',
      'signedTransaction': 'jws-switch',
    });
    await tester.pumpAndSettle();
    expect(storeCtrl.billingEvents, isEmpty);
    expect(find.text('账号已切换，请恢复购买。'), findsOneWidget);
    await _closeDialog(tester);

    // 2) Direct redeem account switch guard.
    final directCtrl = _Controller()..redeemPending = Completer<void>();
    await _pump(tester, directCtrl, size: const Size(960, 800));
    await tester.tap(find.text('兑换码激活'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'CODE-SWITCH');
    await tester.tap(find.text('确认兑换'));
    await tester.pump();
    directCtrl.accountUser = const AccountUserDto(id: 2);
    directCtrl.notifyListeners();
    await tester.pump();
    directCtrl.redeemPending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('兑换成功。'), findsNothing);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
  });

  testWidgets('signed-out purchase window never fabricates prices and opens login without stacking', (
    tester,
  ) async {
    final controller = _Controller()
      ..accountUser = null
      ..aiEntitlement = null;
    await _pump(tester, controller, size: const Size(960, 800));

    expect(find.text('登录领取 3 天免费试用'), findsOneWidget);
    for (final fake in ['¥6', '¥12', '¥25', '¥49', '¥99', '¥199']) {
      expect(find.text(fake), findsNothing);
    }

    // Redeem rejects when signed out without calling server.
    await tester.tap(find.text('兑换码激活'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'ABC123');
    await tester.tap(find.text('确认兑换'));
    await tester.pumpAndSettle();
    expect(find.text('请先登录。'), findsOneWidget);
    expect(controller.redemptionRequests, 0);

    // Tapping 登录 closes purchase dialog first and opens login dialog alone.
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    expect(find.byType(AiSubscriptionDialog), findsNothing);
    expect(find.byType(DialogPane), findsOneWidget);
    expect(find.text('通过浏览器登录（推荐）'), findsOneWidget);
  });

  testWidgets('redeem code Enter ignores active IME composition', (tester) async {
    final controller = _Controller();
    await _pump(tester, controller, size: const Size(960, 800));
    await tester.tap(find.text('兑换码激活'));
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.value = const TextEditingValue(
      text: 'KEYTAO',
      selection: TextSelection.collapsed(offset: 6),
      composing: TextRange(start: 0, end: 6),
    );
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(controller.redemptionRequests, 0);
  });

  for (final width in [320.0, 390.0, 700.0, 1200.0]) {
    testWidgets('plan card and purchase dialog fit width $width at 1.5x scale, dark and reduced motion', (
      tester,
    ) async {
      final platform = width < 600
          ? BridgePlatform.android
          : BridgePlatform.macOs;
      final controller = _Controller(platform: platform, status: 'ACTIVE');
      await _pump(
        tester,
        controller,
        size: Size(width, 844),
        scheme: UiColorSchemeDto.dark,
        textScale: 1.5,
        reducedMotion: true,
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: AiCurrentPlanCard(
            controller: controller,
            showUsage: true,
            showRefresh: true,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // Android touch targets use their drawn 44 px or larger bounds.
      if (platform == BridgePlatform.android) {
        final ctaRect = tester.getRect(
          find.ancestor(
            of: find.text('升级额度'),
            matching: find.byType(AppButton),
          ),
        );
        expect(ctaRect.height, greaterThanOrEqualTo(44));
        final refreshRect = tester.getRect(
          find.ancestor(
            of: find.bySemanticsLabel('刷新额度'),
            matching: find.byType(AppIconButton),
          ),
        );
        expect(refreshRect.height, greaterThanOrEqualTo(44));
      }

      // Open purchase dialog from card and verify zero overflow at width/scale.
      await tester.ensureVisible(find.text('升级额度'));
      await tester.pump();
      await tester.tap(find.text('升级额度'));
      await tester.pumpAndSettle();
      expect(find.byType(AiSubscriptionDialog), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _closeDialog(tester);
    });
  }

  testWidgets('finding 1: app-wide single trial claim across 我的 reopen and card + purchase dialog', (
    tester,
  ) async {
    // (a) 我的: tap 开启试用, close 我的, reopen 我的, tap again -> single claim.
    final c1 = _Controller(status: 'NONE')
      ..activateOnRefresh = false
      ..claimPending = Completer<void>();
    await _pump(tester, c1, body: AppShell(controller: c1));
    final meButton = find.descendant(
      of: find
          .ancestor(
            of: find.byKey(const ValueKey('open-logs')),
            matching: find.byType(Column),
          )
          .first,
      matching: find.bySemanticsLabel('我的'),
    );
    await tester.tap(meButton);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(DialogPane), matching: find.text('开启试用')),
    );
    await tester.pump();
    expect(c1.claims, 1);

    await _closeDialog(tester);
    await tester.tap(meButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final claimInMe = find.descendant(
      of: find.byType(DialogPane),
      matching: find.text('开启试用'),
    );
    await tester.tap(claimInMe);
    await tester.pump();
    expect(c1.claims, 1);
    c1.claimPending!.complete();
    await tester.pumpAndSettle();
    await _closeDialog(tester);

    // (b) AI page card + purchase dialog while running -> single claim.
    final c2 = _Controller(status: 'NONE')
      ..activateOnRefresh = false
      ..claimPending = Completer<void>();
    await _pump(
      tester,
      c2,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(
          controller: c2,
          showUsage: true,
          showRefresh: true,
        ),
      ),
    );
    await tester.tap(find.text('开启试用'));
    await tester.pump();
    expect(c2.claims, 1);

    unawaited(
      showAiSubscriptionDialog(
        tester.element(find.byType(Scaffold).first),
        c2,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(
      find.descendant(of: find.byType(DialogPane), matching: find.text('开启试用')),
    );
    await tester.pump();
    expect(c2.claims, 1);
    c2.claimPending!.complete();
    await tester.pumpAndSettle();
    await _closeDialog(tester);
  });

  testWidgets('finding 2: shows refresh error and 刷新用量 even when old entitlement is loaded', (
    tester,
  ) async {
    final c = _Controller(status: 'ACTIVE')
      ..activateOnRefresh = false
      ..aiEntitlementError = '同步超时';
    await _pump(
      tester,
      c,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(
          controller: c,
          showUsage: true,
          showRefresh: true,
        ),
      ),
    );
    expect(find.text('同步超时'), findsOneWidget);
    expect(find.text('刷新用量'), findsOneWidget);

    unawaited(
      showAiSubscriptionDialog(
        tester.element(find.byType(Scaffold).first),
        c,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byType(DialogPane), matching: find.text('同步超时')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byType(DialogPane), matching: find.text('刷新用量')),
      findsOneWidget,
    );
    await _closeDialog(tester);
  });

  testWidgets('finding 3: EXPIRED without bonus pack says 订阅已到期, not bonus pack copy', (
    tester,
  ) async {
    final c1 = _Controller(status: 'EXPIRED')..activateOnRefresh = false;
    await _pump(tester, c1);
    expect(find.text('订阅已到期'), findsOneWidget);
    expect(find.text('订阅已到期（当前可继续使用单次额度包）'), findsNothing);
    await _closeDialog(tester);

    final c2 = _Controller(status: 'EXPIRED')..activateOnRefresh = false;
    await _pump(
      tester,
      c2,
      body: AiUsageSummary(controller: c2),
    );
    expect(find.text('订阅已到期'), findsOneWidget);
    expect(find.text('订阅已到期（当前可继续使用单次额度包）'), findsNothing);
  });

  testWidgets('finding 4: ai-daily with predict remaining shows no predict-exhausted notice and secondary CTA', (
    tester,
  ) async {
    final c = _Controller(status: 'ACTIVE')..activateOnRefresh = false;
    c.aiEntitlement = AiEntitlementState(
      jsonEncode({
        ...c.aiEntitlement!.data,
        'tier': 'lite',
        'planName': '轻享版 Lite',
        'usage': {
          'remaining': {
            'dailyPredict': 32,
            'dailyTransform': 0,
            'monthlyPredict': 158,
            'monthlyTransform': 78,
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
    await _pump(
      tester,
      c,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(
          controller: c,
          showUsage: true,
          showRefresh: true,
        ),
      ),
    );
    expect(find.text('今日 AI 额度已用完'), findsNothing);
    expect(find.textContaining('云端联想与纠错今日已达上限'), findsNothing);
    final cta = tester.widget<AppButton>(
      find.ancestor(of: find.text('升级额度'), matching: find.byType(AppButton)),
    );
    expect(cta.rank, ButtonRank.secondary);
  });

  testWidgets('finding 5: account A claim error never reaches account B after switch', (
    tester,
  ) async {
    final c = _Controller(status: 'NONE')
      ..activateOnRefresh = false
      ..claimPending = Completer<void>()
      ..claimError = 'A 的试用领取失败';
    await _pump(tester, c);
    await tester.tap(find.text('开启试用'));
    await tester.pump();

    c.accountUser = const AccountUserDto(id: 2);
    c.notifyListeners();
    await tester.pump();

    c.claimPending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('A 的试用领取失败'), findsNothing);
    expect(c.takePendingToast(), isNull);
  });

  testWidgets('finding 6: closing window preserves redeem and store verification outcomes once', (
    tester,
  ) async {
    // (a) Redeem closes and reopens while in flight -> success still shown.
    final direct = _Controller()
      ..activateOnRefresh = false
      ..redeemPending = Completer<void>();
    await _pump(tester, direct);
    await tester.tap(find.text('兑换码激活'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'REOPEN-OK');
    await tester.tap(find.text('确认兑换'));
    await tester.pump();
    await _closeDialog(tester);

    unawaited(
      showAiSubscriptionDialog(
        tester.element(find.byType(Scaffold).first),
        direct,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    direct.redeemPending!.complete();
    await tester.pumpAndSettle();
    expect(find.text('兑换成功。'), findsOneWidget);
    await _closeDialog(tester);

    // (b) Store verification fails while dialog is closed -> immediate toast +
    // shown once with recovery hint on reopen.
    final store = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
    )
      ..activateOnRefresh = false
      ..failVerification = true;
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    final purchaseWait = Completer<Map<String, dynamic>>();
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': 'apple.pro_monthly', 'price': 'US\$12.99'},
          ];
        case 'purchase':
          return purchaseWait.future;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    await _pump(tester, store, size: const Size(390, 844));
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pump();
    await _closeDialog(tester);

    purchaseWait.complete({
      'status': 'purchased',
      'productId': 'apple.pro_monthly',
      'transactionId': 'tx-fail',
      'signedTransaction': 'jws-fail',
    });
    await tester.pumpAndSettle();
    final toast = store.takePendingToast();
    expect(toast, contains('verification failed'));
    expect(toast, contains('恢复购买'));

    // Reopen shows it once.
    unawaited(
      showAiSubscriptionDialog(
        tester.element(find.byType(Scaffold).first),
        store,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('恢复购买'), findsAtLeastNWidgets(2));
    expect(find.textContaining('verification failed'), findsOneWidget);
    await _closeDialog(tester);

    // Reopening a second time does not replay the one-shot detail, while the
    // persistent unverified payment state remains until restored.
    unawaited(
      showAiSubscriptionDialog(
        tester.element(find.byType(Scaffold).first),
        store,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('verification failed'), findsNothing);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsOneWidget);
    await _closeDialog(tester);

    // (c) Store verification fails while closed -> opening 我的 shows both
    // persistent state and one-shot detail; second open keeps persistent state.
    final meStore = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
    )
      ..activateOnRefresh = false
      ..failVerification = true;
    final mePurchaseWait = Completer<Map<String, dynamic>>();
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': 'apple.pro_monthly', 'price': 'US\$12.99'},
          ];
        case 'purchase':
          return mePurchaseWait.future;
        default:
          return null;
      }
    });
    await _pump(tester, meStore, size: const Size(390, 844));
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pump();
    await _closeDialog(tester);

    mePurchaseWait.complete({
      'status': 'purchased',
      'productId': 'apple.pro_monthly',
      'transactionId': 'tx-fail-me',
      'signedTransaction': 'jws-fail-me',
    });
    await tester.pumpAndSettle();
    expect(meStore.takePendingToast(), contains('恢复购买'));

    unawaited(
      showAccountDialog(
        tester.element(find.byType(Scaffold).first),
        meStore,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('verification failed'), findsOneWidget);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsOneWidget);
    expect(find.text('恢复购买'), findsOneWidget);
    await _closeDialog(tester);

    unawaited(
      showAccountDialog(
        tester.element(find.byType(Scaffold).first),
        meStore,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('verification failed'), findsNothing);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsOneWidget);
    await _closeDialog(tester);
  });

  testWidgets('finding 7 (Part E): closes 我的/menus only; LeaveGuard and plain forms stay with text', (
    tester,
  ) async {
    // (a) 我的 open + keytao://ime/ai-subscribe -> 我的 closes, single dialog.
    final c = _Controller(status: 'ACTIVE');
    await _pump(tester, c, body: AppShell(controller: c));
    await tester.tap(
      find.descendant(
        of: find
            .ancestor(
              of: find.byKey(const ValueKey('open-logs')),
              matching: find.byType(Column),
            )
            .first,
        matching: find.bySemanticsLabel('我的'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(DialogPane), findsOneWidget);

    expect(c.handleLuaActionUrl('keytao://ime/ai-subscribe'), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    expect(find.byType(DialogPane), findsOneWidget);
    await _closeDialog(tester);

    // (b) Dirty LeaveGuard form stays untouched with its typed text and
    // purchase window opens above it.
    final hostContext = tester.element(find.byType(AppShell).first);
    final guardedCtrl = TextEditingController(text: '未保存草稿');
    addTearDown(guardedCtrl.dispose);
    unawaited(
      showAppDialog<void>(
        hostContext,
        builder: (_) => LeaveGuard(
          dirty: () => true,
          ask: () async => false,
          child: DialogPane(
            title: '未保存窗口',
            child: AppTextField(label: '草稿', controller: guardedCtrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('未保存窗口'), findsOneWidget);

    unawaited(showAiSubscriptionDialog(hostContext, c));
    await tester.pumpAndSettle();
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    // Closing purchase window reveals the untouched guarded form with its text.
    Navigator.of(
      tester.element(find.byType(AiSubscriptionDialog)),
    ).pop();
    await tester.pumpAndSettle();
    expect(find.text('未保存窗口'), findsOneWidget);
    expect(guardedCtrl.text, '未保存草稿');
    Navigator.of(hostContext).pop();
    await tester.pumpAndSettle();

    // (c) Plain form without LeaveGuard also stays with its text.
    final plainCtrl = TextEditingController(text: 'https://git.example/repo');
    addTearDown(plainCtrl.dispose);
    unawaited(
      showAppDialog<void>(
        hostContext,
        builder: (_) => DialogPane(
          title: 'Git 方案',
          child: AppTextField(label: '地址', controller: plainCtrl),
        ),
      ),
    );
    await tester.pumpAndSettle();
    unawaited(showAiSubscriptionDialog(hostContext, c));
    await tester.pumpAndSettle();
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    Navigator.of(
      tester.element(find.byType(AiSubscriptionDialog)),
    ).pop();
    await tester.pumpAndSettle();
    expect(find.text('Git 方案'), findsOneWidget);
    expect(plainCtrl.text, 'https://git.example/repo');
    Navigator.of(hostContext).pop();
    await tester.pumpAndSettle();

    // (d) Menu sheet closes before opening purchase window.
    unawaited(
      showAppDialog<void>(
        hostContext,
        builder: (ctx) => DialogPane(
          title: '选项',
          child: MenuLines(
            entries: [MenuEntry('项一', onPress: () => Navigator.pop(ctx))],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MenuLines), findsOneWidget);
    unawaited(showAiSubscriptionDialog(hostContext, c));
    await tester.pumpAndSettle();
    expect(find.byType(MenuLines), findsNothing);
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    await _closeDialog(tester);
  });

  testWidgets('finding 8: login returns to purchase dialog or continues trial claim; cancel does nothing', (
    tester,
  ) async {
    // (a) Purchase dialog -> 登录 -> cancel -> does not reopen.
    final c1 = _Controller()
      ..activateOnRefresh = false
      ..accountUser = null
      ..aiEntitlement = null;
    await _pump(tester, c1);
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    expect(find.text('通过浏览器登录（推荐）'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(DialogPane), findsNothing);

    // (b) Purchase dialog -> 登录 -> sign in -> returns to purchase dialog.
    unawaited(
      showAiSubscriptionDialog(
        tester.element(find.byType(Scaffold).first),
        c1,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('或使用账号密码直接登录'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'alice');
    await tester.enterText(find.byType(TextField).last, 'secret');
    await tester.tap(
      find.byWidgetPredicate(
        (w) => w is AppButton && w.rank == ButtonRank.primary,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    expect(find.byType(DialogPane), findsOneWidget);
    await _closeDialog(tester);

    // (c) Card 开启试用 while signed out -> sign in -> continues trial claim.
    final c2 = _Controller()
      ..activateOnRefresh = false
      ..accountUser = null
      ..aiEntitlement = null;
    await _pump(
      tester,
      c2,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(
          controller: c2,
          showUsage: true,
          showRefresh: true,
        ),
      ),
    );
    await tester.tap(find.text('开启试用'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('或使用账号密码直接登录'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'alice');
    await tester.enterText(find.byType(TextField).last, 'secret');
    await tester.tap(
      find.descendant(
        of: find.byType(DialogPane),
        matching: find.byWidgetPredicate(
          (w) => w is AppButton && w.rank == ButtonRank.primary,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(c2.claims, 1);
    expect(find.text('试用中 · 剩 2 天'), findsOneWidget);
  });

  testWidgets('finding 9: long foreign store prices never overflow or clip with real fonts up to 2.0x', (
    tester,
  ) async {
    await tester.runAsync(loadShotFonts);
    const prices = [
      {'productId': 'apple.lite_monthly', 'price': 'US\$12.99'},
      {'productId': 'apple.pro_monthly', 'price': 'CA\$134.99'},
      {'productId': 'apple.max_monthly', 'price': 'IDR 1.234.567,00'},
    ];
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    messenger.setMockMethodCallHandler(apple, (call) async {
      if (call.method == 'loadProducts') return prices;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    for (final width in [320.0, 390.0, 700.0, 1200.0]) {
      for (final scale in [1.0, 1.5, 2.0]) {
        final c = _Controller(
          channel: BillingChannel.appStore,
          platform: BridgePlatform.ios,
          status: 'ACTIVE',
        )..activateOnRefresh = false;
        await _pump(
          tester,
          c,
          size: Size(width, 900),
          textScale: scale,
        );
        expect(
          tester.takeException(),
          isNull,
          reason: 'width=$width scale=$scale',
        );
        final dialogRect = tester.getRect(find.byType(DialogPane));
        for (final price in ['US\$12.99', 'CA\$134.99', 'IDR 1.234.567,00']) {
          final f = find.text(price);
          expect(f, findsOneWidget);
          final rect = tester.getRect(f);
          expect(
            rect.left,
            greaterThanOrEqualTo(dialogRect.left),
            reason: '$price left clipped at width=$width scale=$scale',
          );
          expect(
            rect.right,
            lessThanOrEqualTo(dialogRect.right + 0.5),
            reason: '$price right clipped at width=$width scale=$scale',
          );
        }
        // Screen reader name of store plan names the period.
        expect(
          find.bySemanticsLabel(RegExp('专业版 Pro.*CA\\\$134\\.99，月付')),
          findsOneWidget,
        );
        await _closeDialog(tester);
      }
    }
  });

  testWidgets('findings 10 & 12: trial-used free card says 订阅; offline/loading use 14px body style', (
    tester,
  ) async {
    // Finding 10: trial used, no plan, no pack -> 订阅.
    final c1 = _Controller(status: 'NONE')..activateOnRefresh = false;
    c1.aiEntitlement = AiEntitlementState(
      jsonEncode({
        ...c1.aiEntitlement!.data,
        'canClaimTrial': false,
        'hasUsedTrial': true,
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
          'bonus': {'predict': 0, 'transform': 0},
        },
      }),
    );
    await _pump(
      tester,
      c1,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(controller: c1, showUsage: true, showRefresh: true),
      ),
    );
    expect(find.text('订阅'), findsOneWidget);
    expect(find.text('升级额度'), findsNothing);

    // Finding 12: offline error & loading texts have explicit 14px / 20px style on AiPage.
    final c2 = _Controller(status: 'NONE')
      ..activateOnRefresh = false
      ..aiEntitlement = null
      ..aiEntitlementError = '无法连接 AI 服务，请检查网络后重试。';
    await _pump(tester, c2, body: AiPage(controller: c2));
    final errText = tester.widget<Text>(
      find.text('无法连接 AI 服务，请检查网络后重试。'),
    );
    expect(errText.style?.fontSize, 14);
    expect(errText.style?.height, closeTo(20 / 14, 0.01));
  });

  testWidgets('notes: web return clears hint and stalled native purchase releases UI while locking product', (
    tester,
  ) async {
    // 1) Web return clears waiting hint.
    final webCtrl = _Controller(status: 'ACTIVE')..activateOnRefresh = false;
    await _pump(tester, webCtrl);
    await tester.tap(find.text('前往网页升级与管理'));
    await tester.pumpAndSettle();
    expect(find.textContaining('完成后点击网页'), findsOneWidget);
    expect(webCtrl.handleLuaActionUrl('keytao://ime/billing-return'), isTrue);
    await tester.pumpAndSettle();
    expect(find.textContaining('完成后点击网页'), findsNothing);
    await _closeDialog(tester);

    // 2) Stalled native store purchase releases after timeout while keeping
    // the same product locked against a second native call.
    final prevTimeout = aiBillingPurchaseTimeout;
    aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
    addTearDown(() => aiBillingPurchaseTimeout = prevTimeout);

    final storeCtrl = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
      status: 'ACTIVE',
    )..activateOnRefresh = false;
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    var purchaseCalls = 0;
    final stalled = Completer<Map<String, dynamic>>();
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': 'apple.lite_monthly', 'price': '¥6.00'},
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          purchaseCalls++;
          return stalled.future;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    await _pump(tester, storeCtrl, size: const Size(390, 844));
    final buyBtn = find.ancestor(
      of: find.text('通过 App Store 购买'),
      matching: find.byType(AppButton),
    );
    await tester.tap(buyBtn);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpAndSettle();
    expect(find.textContaining('应用商店响应较慢'), findsOneWidget);
    // Same product stays disabled against a second native purchase.
    expect(tester.widget<AppButton>(buyBtn).onPress, isNull);
    // Unrelated controls (like 恢复购买 and switching to Lite) are released!
    final restoreBtn = find.ancestor(
      of: find.text('恢复购买'),
      matching: find.byType(AppButton),
    );
    expect(tester.widget<AppButton>(restoreBtn).onPress, isNotNull);
    await tester.tap(find.byKey(const ValueKey('ai-plan-lite')));
    await tester.pumpAndSettle();
    expect(tester.widget<AppButton>(buyBtn).onPress, isNotNull);
    expect(purchaseCalls, 1);

    stalled.complete({'status': 'cancelled', 'productId': 'apple.pro_monthly'});
    await tester.pumpAndSettle();
    expect(find.text('购买已取消。'), findsOneWidget);
  });

  testWidgets('round3 A1-A2: unverified payment is per-account persistent state, never overwritten', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    var failCatalog = false;
    var nextPurchaseResult = Completer<Map<String, dynamic>>();
    var restoreItems = <Map<String, dynamic>>[];
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          if (failCatalog) {
            throw PlatformException(code: 'ERR', message: '商店价格拉取失败');
          }
          return [
            {'productId': 'apple.lite_monthly', 'price': '¥6.00'},
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          return nextPurchaseResult.future;
        case 'restorePurchases':
          return restoreItems;
        case 'finishTransaction':
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final c = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
      status: 'NONE',
    )
      ..activateOnRefresh = false
      ..failVerification = true
      ..verifyPending = Completer<void>();

    await _pump(
      tester,
      c,
      size: const Size(390, 844),
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(controller: c, showUsage: true),
      ),
    );

    // Open purchase dialog as account A (id=1), pay, start verification.
    final host = tester.element(find.byType(Scaffold).first);
    unawaited(showAiSubscriptionDialog(host, c));
    await tester.pumpAndSettle();
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pump();
    nextPurchaseResult.complete({
      'status': 'purchased',
      'productId': 'apple.pro_monthly',
      'transactionId': 'tx-r3-1',
      'signedTransaction': 'jws-r3-1',
    });
    await tester.pump();

    // Switch account to B while verification is running, then fail verification.
    c.accountUser = const AccountUserDto(id: 2);
    c.notifyListeners();
    await tester.pump();
    c.verifyPending!.complete();
    c.verifyPending = null;
    await tester.pumpAndSettle();

    // Hidden for B and when signed out.
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNothing);
    c.accountUser = null;
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNothing);

    // Back to A: visible on BOTH purchase window and AI card, and survives close/reopen.
    c.accountUser = const AccountUserDto(id: 1);
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNWidgets(2));
    await _closeDialog(tester);

    // Price error on reopen does NOT wipe unverified banner; both stand side by side.
    failCatalog = true;
    unawaited(showAiSubscriptionDialog(host, c));
    await tester.pumpAndSettle();
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNWidgets(2));
    expect(find.textContaining('商店价格拉取失败'), findsOneWidget);
    await _closeDialog(tester);

    // Cancelled second purchase does NOT wipe unverified banner; both stand side by side.
    failCatalog = false;
    nextPurchaseResult = Completer<Map<String, dynamic>>();
    unawaited(showAiSubscriptionDialog(host, c));
    await tester.pumpAndSettle();
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pump();
    nextPurchaseResult.complete({
      'status': 'cancelled',
      'productId': 'apple.pro_monthly',
    });
    await tester.pumpAndSettle();
    expect(find.text('购买已取消。'), findsOneWidget);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNWidgets(2));

    // Trial claim does NOT wipe unverified banner.
    await tester.tap(
      find.descendant(of: find.byType(DialogPane), matching: find.text('开启试用')),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNWidgets(2));

    // Empty restore while verification is still failing keeps the unverified banner visible.
    restoreItems = [];
    await tester.tap(
      find
          .descendant(of: find.byType(DialogPane), matching: find.text('恢复购买'))
          .first,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNWidgets(2));
    expect(find.text('没有可恢复的购买。'), findsNothing);

    // Once verification succeeds, restore finishes the order and clears the banner everywhere.
    c.failVerification = false;
    await tester.tap(
      find
          .descendant(of: find.byType(DialogPane), matching: find.text('恢复购买'))
          .first,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNothing);
    expect(find.text('购买已恢复。'), findsOneWidget);
    await _closeDialog(tester);
  });

  testWidgets('round3 A3: failure 40ms (desktop) and 100ms (phone) after close is not lost', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    late Completer<Map<String, dynamic>> purchaseWait;
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          return purchaseWait.future;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    for (final (size, delayMs) in [
      (const Size(1200, 820), 40),
      (const Size(390, 844), 100),
    ]) {
      purchaseWait = Completer<Map<String, dynamic>>();
      final c = _Controller(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
      )
        ..activateOnRefresh = false
        ..failVerification = true;
      await _pump(tester, c, size: size);
      await tester.tap(find.text('通过 App Store 购买'));
      await tester.pump();
      // Begin closing dialog WITHOUT settling (still mounted, isActive == false).
      Navigator.of(tester.element(find.byType(DialogPane).first)).pop();
      await tester.pump(Duration(milliseconds: delayMs));
      purchaseWait.complete({
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-close-$delayMs',
        'signedTransaction': 'jws-close-$delayMs',
      });
      await tester.pumpAndSettle();
      expect(
        c.takePendingToast(),
        contains('verification failed'),
        reason: 'delay=$delayMs',
      );
      expect(c.hasUnverifiedStoreOrders, isTrue, reason: 'delay=$delayMs');

      // Reopen: unverified state + one-shot detail both present.
      unawaited(
        showAiSubscriptionDialog(
          tester.element(find.byType(Scaffold).first),
          c,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('已支付的订单尚未完成验证'), findsOneWidget);
      expect(find.textContaining('verification failed'), findsOneWidget);
      await _closeDialog(tester);
    }
  });

  testWidgets('round3 A4 / round4: Google Play code 7 runs restore at once so real orders decide', (
    tester,
  ) async {
    final prevTimeout = aiBillingPurchaseTimeout;
    aiBillingPurchaseTimeout = const Duration(milliseconds: 40);
    addTearDown(() => aiBillingPurchaseTimeout = prevTimeout);

    final messenger = tester.binding.defaultBinaryMessenger;
    const google = MethodChannel('keytao/billing/google');
    var restoreCalls = 0;
    var purchaseWait = Completer<Map<String, dynamic>>();
    var restoreOrders = <Map<String, dynamic>>[
      {
        'status': 'purchased',
        'productId': 'google.pro_monthly',
        'purchaseToken': 'tok-7-fail',
        'accountToken': 'play-account',
      },
    ];
    messenger.setMockMethodCallHandler(google, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': 'google.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          return purchaseWait.future;
        case 'restorePurchases':
          restoreCalls++;
          return restoreOrders;
        case 'acknowledgePurchase':
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(google, null));

    final c = _Controller(
      channel: BillingChannel.googlePlay,
      platform: BridgePlatform.android,
    )
      ..activateOnRefresh = false
      ..failVerification = true;
    await _pump(tester, c, size: const Size(390, 844));
    await tester.tap(find.text('通过 Google Play 购买'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pumpAndSettle();
    expect(find.textContaining('应用商店响应较慢'), findsOneWidget);

    purchaseWait.complete({
      'status': 'error',
      'code': 7,
      'message': 'ITEM_ALREADY_OWNED',
    });
    await tester.pumpAndSettle();

    expect(restoreCalls, 1);
    expect(find.text('应用商店购买失败，请重试。'), findsNothing);
    expect(find.textContaining('应用商店响应较慢'), findsNothing);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsOneWidget);
    expect(
      c.unverifiedStoreOrdersFor(1).map((o) => o.orderId),
      contains('tok-7-fail'),
    );

    c.failVerification = false;
    await tester.tap(
      find
          .descendant(of: find.byType(DialogPane), matching: find.text('恢复购买'))
          .first,
    );
    await tester.pumpAndSettle();
    expect(c.hasUnverifiedStoreOrders, isFalse);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNothing);

    purchaseWait = Completer<Map<String, dynamic>>();
    restoreOrders = [
      {
        'status': 'purchased',
        'productId': 'google.pro_monthly',
        'purchaseToken': 'tok-other',
        'accountToken': 'play-account-99',
      },
    ];
    await tester.tap(find.text('通过 Google Play 购买'));
    await tester.pump();
    purchaseWait.complete({'status': 'error', 'code': 7});
    await tester.pumpAndSettle();
    expect(c.hasUnverifiedStoreOrders, isFalse);
    expect(
      find.text('购买已恢复。另有订单属于其他账号，请登录购买时的账号后恢复。'),
      findsOneWidget,
    );
    await _closeDialog(tester);
  });

  testWidgets('round3 A5: restart unfinished purchase via listenForUpdates verifies or enters unverified state', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    final finished = <String>[];
    messenger.setMockMethodCallHandler(apple, (call) async {
      if (call.method == 'finishTransaction') {
        finished.add('${(call.arguments as Map)['transactionId']}');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    Future<void> pushStoreUpdate(String txId) async {
      final codec = const StandardMethodCodec();
      final bytes = codec.encodeMethodCall(
        MethodCall('transactionUpdated', {
          'productId': 'apple.pro_monthly',
          'transactionId': txId,
          'signedTransaction': 'jws-$txId',
        }),
      );
      await messenger.handlePlatformMessage(
        'keytao/billing/apple',
        bytes,
        (_) {},
      );
    }

    // (a) Verification fails on restart -> enters unverified state on card.
    final failCore = _RestartVerifyCore(failVerify: true);
    RustLib.initMock(api: failCore);
    addTearDown(RustLib.dispose);
    final cFail = _RestartStoreController();
    await cFail.refreshAiEntitlement();
    await _pump(
      tester,
      cFail,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(controller: cFail, showUsage: true),
      ),
    );
    await pushStoreUpdate('tx-restart-fail');
    await tester.pumpAndSettle();
    expect(finished, isEmpty);
    expect(cFail.hasUnverifiedStoreOrders, isTrue);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsOneWidget);
    cFail.billingService.dispose();
    RustLib.dispose();

    // (b) Verification succeeds on restart -> verifies, finishes, no banner.
    final okCore = _RestartVerifyCore(failVerify: false);
    RustLib.initMock(api: okCore);
    final cOk = _RestartStoreController();
    await cOk.refreshAiEntitlement();
    await _pump(
      tester,
      cOk,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(controller: cOk, showUsage: true),
      ),
    );
    await pushStoreUpdate('tx-restart-ok');
    await tester.pumpAndSettle();
    expect(okCore.verified, contains('jws-tx-restart-ok:pro_monthly'));
    expect(finished, contains('tx-restart-ok'));
    expect(cOk.hasUnverifiedStoreOrders, isFalse);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNothing);
    cOk.billingService.dispose();
  });

  testWidgets('round3 B: late success clears slow-store banner; closing 我的 keeps AI card handler', (
    tester,
  ) async {
    final prevTimeout = aiBillingPurchaseTimeout;
    aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
    addTearDown(() => aiBillingPurchaseTimeout = prevTimeout);

    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    final purchaseWait = Completer<Map<String, dynamic>>();
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          return purchaseWait.future;
        case 'finishTransaction':
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final c = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
      status: 'ACTIVE',
    )..activateOnRefresh = false;
    await _pump(tester, c, size: const Size(390, 844));
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpAndSettle();
    expect(find.textContaining('应用商店响应较慢'), findsOneWidget);

    purchaseWait.complete({
      'status': 'purchased',
      'productId': 'apple.pro_monthly',
      'transactionId': 'tx-late-ok',
      'signedTransaction': 'jws-late-ok',
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('应用商店响应较慢'), findsNothing);
    await _closeDialog(tester);
  });

  testWidgets('round3 C: login closes only its own route; form above stays and late sign-in after cancel never pops page', (
    tester,
  ) async {
    // (a) Form opened above login with onSignedIn stays intact with its text.
    final c1 = _Controller()
      ..activateOnRefresh = false
      ..accountUser = null
      ..aiEntitlement = null;
    await _pump(tester, c1, body: const Center(child: Text('主页面内容')));
    final host1 = tester.element(find.byType(Scaffold).first);
    unawaited(showAiSubscriptionDialog(host1, c1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('登录'));
    await tester.pumpAndSettle();
    expect(find.text('通过浏览器登录（推荐）'), findsOneWidget);

    final wordCtrl = TextEditingController(text: '新词条');
    addTearDown(wordCtrl.dispose);
    unawaited(
      showAppDialog<void>(
        host1,
        builder: (_) => LeaveGuard(
          dirty: () => true,
          ask: () async => false,
          child: DialogPane(
            title: '加词表单',
            child: AppTextField(label: '词条', controller: wordCtrl),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('加词表单'), findsOneWidget);

    // Browser sign-in arrives while 加词表单 is above login.
    c1.accountUser = const AccountUserDto(id: 7, nickname: 'alice');
    c1.setStatus('ACTIVE');
    c1.notifyListeners();
    await tester.pumpAndSettle();

    // Purchase window returns above 加词表单; closing purchase reveals untouched 加词表单.
    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    expect(find.text('通过浏览器登录（推荐）'), findsNothing);
    Navigator.of(tester.element(find.byType(AiSubscriptionDialog))).pop();
    await tester.pumpAndSettle();
    expect(find.text('加词表单'), findsOneWidget);
    expect(wordCtrl.text, '新词条');
    Navigator.of(host1).pop();
    await tester.pumpAndSettle();
    expect(find.text('主页面内容'), findsOneWidget);

    // (b) Account arriving 30ms or 120ms after tapping 取消 never pops underlying page.
    for (final delayMs in [30, 120]) {
      final c2 = _Controller()
        ..activateOnRefresh = false
        ..accountUser = null
        ..aiEntitlement = null;
      var signedInCalled = false;
      await _pump(tester, c2, body: const Center(child: Text('主页面仍在')));
      final host2 = tester.element(find.byType(Scaffold).first);
      unawaited(
        showAccountDialog(
          host2,
          c2,
          onSignedIn: () => signedInCalled = true,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pump(Duration(milliseconds: delayMs));
      c2.accountUser = const AccountUserDto(id: 8, nickname: 'late');
      c2.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.text('主页面仍在'), findsOneWidget, reason: 'delay=$delayMs');
      expect(signedInCalled, isFalse, reason: 'delay=$delayMs');
    }
  });

  testWidgets('round3 D: window titles claim 已用完 only when all quota for that scope is 0', (
    tester,
  ) async {
    for (final (status, tier, remaining, reason) in [
      (
        'ACTIVE',
        'lite',
        {'dailyPredict': 32, 'dailyTransform': 0, 'monthlyPredict': 158, 'monthlyTransform': 86},
        AiSubscriptionEntryReason.dailyQuotaExceeded,
      ),
      (
        'ACTIVE',
        'pro',
        {'dailyPredict': 0, 'dailyTransform': 0, 'monthlyPredict': 158, 'monthlyTransform': 0},
        AiSubscriptionEntryReason.monthlyQuotaExceeded,
      ),
      (
        'TRIAL',
        'trial',
        {'dailyPredict': 100, 'dailyTransform': 0, 'monthlyPredict': 100, 'monthlyTransform': 0},
        AiSubscriptionEntryReason.trialExhausted,
      ),
    ]) {
      final c = _Controller(status: status)..activateOnRefresh = false;
      c.aiEntitlement = AiEntitlementState(
        jsonEncode({
          ...c.aiEntitlement!.data,
          'status': status,
          'tier': tier,
          'usage': {
            'remaining': remaining,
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
      await _pump(tester, c, reason: reason);
      expect(find.text('KeyTao AI 订阅'), findsOneWidget, reason: '$reason');
      expect(find.textContaining('已用完'), findsNothing, reason: '$reason');
      await _closeDialog(tester);
    }
  });

  testWidgets('round3 F: used-up pack hides bonus-pack claim and stalled restore releases after timeout', (
    tester,
  ) async {
    // (a) EXPIRED with used-up bonus pack (0 left, history > 0) says 订阅已到期.
    final cExp = _Controller(status: 'EXPIRED')..activateOnRefresh = false;
    cExp.aiEntitlement = AiEntitlementState(
      jsonEncode({
        ...cExp.aiEntitlement!.data,
        'status': 'EXPIRED',
        'trialExpired': false,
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
          'bonus': {'predict': 0, 'transform': 0, 'predictUsed': 100, 'transformUsed': 10},
        },
      }),
    );
    await _pump(tester, cExp);
    expect(find.text('订阅已到期'), findsOneWidget);
    expect(find.textContaining('当前可继续使用单次额度包'), findsNothing);
    await _closeDialog(tester);

    // (b) Stalled 恢复购买 releases both restoreInFlight and other buttons after timeout,
    // and still processes a late store answer when it arrives.
    final prevTimeout = aiBillingPurchaseTimeout;
    aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
    addTearDown(() => aiBillingPurchaseTimeout = prevTimeout);

    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    final stalledRestore = Completer<List<Map<String, dynamic>>>();
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return [
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'restorePurchases':
          return stalledRestore.future;
        case 'finishTransaction':
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final cStore = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
      status: 'ACTIVE',
    )..activateOnRefresh = false;
    await _pump(tester, cStore, size: const Size(390, 844));
    final restoreBtn = find.ancestor(
      of: find.text('恢复购买'),
      matching: find.byType(AppButton),
    );
    final buyBtn = find.ancestor(
      of: find.text('通过 App Store 购买'),
      matching: find.byType(AppButton),
    );
    await tester.tap(restoreBtn);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pumpAndSettle();
    expect(find.textContaining('应用商店响应较慢'), findsOneWidget);
    expect(tester.widget<AppButton>(restoreBtn).onPress, isNotNull);
    expect(tester.widget<AppButton>(buyBtn).onPress, isNotNull);

    stalledRestore.complete([
      {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-restore-late',
        'signedTransaction': 'jws-restore-late',
      },
    ]);
    await tester.pumpAndSettle();
    expect(find.textContaining('应用商店响应较慢'), findsNothing);
    expect(tester.widget<AppButton>(restoreBtn).onPress, isNotNull);
    await _closeDialog(tester);
  });

  testWidgets('round4 1: older Pro restored while Lite fails keeps Lite unverified', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    final finished = <String>[];
    var restoreOrders = <Map<String, dynamic>>[];
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return const [
            {'productId': 'apple.lite_monthly', 'price': '¥6.00'},
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          return {
            'status': 'purchased',
            'productId': 'apple.lite_monthly',
            'transactionId': 'tx-lite',
            'signedTransaction': 'jws-lite',
            'accountToken': 'APPLE-ACCOUNT',
          };
        case 'restorePurchases':
          return restoreOrders;
        case 'finishTransaction':
          finished.add('${(call.arguments as Map)['transactionId']}');
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final c = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
    )..activateOnRefresh = false;
    c.onVerifyApple = (jws, plan) async {
      if (jws == 'jws-lite') throw StateError('lite verify failed');
    };

    await _pump(
      tester,
      c,
      size: const Size(390, 844),
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(controller: c, showUsage: true),
      ),
    );
    final host = tester.element(find.byType(Scaffold).first);
    unawaited(showAiSubscriptionDialog(host, c));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('ai-plan-lite')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pumpAndSettle();
    expect(c.unverifiedStoreOrdersFor(1).map((o) => o.orderId), ['tx-lite']);
    expect(finished, isEmpty);

    restoreOrders = [
      {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-pro',
        'signedTransaction': 'jws-pro',
        'accountToken': 'APPLE-ACCOUNT',
      },
      {
        'status': 'purchased',
        'productId': 'apple.lite_monthly',
        'transactionId': 'tx-lite',
        'signedTransaction': 'jws-lite',
        'accountToken': 'APPLE-ACCOUNT',
      },
    ];
    await tester.tap(
      find
          .descendant(of: find.byType(DialogPane), matching: find.text('恢复购买'))
          .first,
    );
    await tester.pumpAndSettle();

    expect(finished, ['tx-pro']);
    expect(c.unverifiedStoreOrdersFor(1).map((o) => o.orderId), ['tx-lite']);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNWidgets(2));
    expect(find.text('有 1 笔订单验证失败，请稍后重试恢复购买。'), findsOneWidget);
    await _closeDialog(tester);
  });

  testWidgets('round4 2: restore started before a payment never clears the new order', (
    tester,
  ) async {
    final prevTimeout = aiBillingPurchaseTimeout;
    aiBillingPurchaseTimeout = const Duration(milliseconds: 40);
    addTearDown(() => aiBillingPurchaseTimeout = prevTimeout);

    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    final purchaseWait = Completer<Map<String, dynamic>>();
    final restoreWait = Completer<List<Map<String, dynamic>>>();
    final finished = <String>[];
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return const [
            {'productId': 'apple.lite_monthly', 'price': '¥6.00'},
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          return purchaseWait.future;
        case 'restorePurchases':
          return restoreWait.future;
        case 'finishTransaction':
          finished.add('${(call.arguments as Map)['transactionId']}');
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final c = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
    )..activateOnRefresh = false;
    c.onVerifyApple = (jws, plan) async {
      if (jws == 'jws-lite-new') throw StateError('lite verify failed');
    };

    await _pump(tester, c, size: const Size(390, 844));
    await tester.tap(find.byKey(const ValueKey('ai-plan-lite')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pumpAndSettle();

    await tester.tap(find.text('恢复购买'));
    await tester.pump();

    purchaseWait.complete({
      'status': 'purchased',
      'productId': 'apple.lite_monthly',
      'transactionId': 'tx-lite-new',
      'signedTransaction': 'jws-lite-new',
      'accountToken': 'apple-account',
    });
    await tester.pumpAndSettle();
    expect(c.unverifiedStoreOrdersFor(1).map((o) => o.orderId), ['tx-lite-new']);

    restoreWait.complete([
      {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-pro-old',
        'signedTransaction': 'jws-pro-old',
        'accountToken': 'apple-account',
      },
    ]);
    await tester.pumpAndSettle();

    expect(finished, ['tx-pro-old']);
    expect(c.unverifiedStoreOrdersFor(1).map((o) => o.orderId), ['tx-lite-new']);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsOneWidget);
    await _closeDialog(tester);
  });

  testWidgets('round4 3-4: foreign order of A while B is signed in (both channels) + B order behind A', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    for (final (channelName, billingChannel, platform, tokenKey, idKey) in [
      (
        'keytao/billing/apple',
        BillingChannel.appStore,
        BridgePlatform.ios,
        'apple',
        'transactionId',
      ),
      (
        'keytao/billing/google',
        BillingChannel.googlePlay,
        BridgePlatform.android,
        'google',
        'purchaseToken',
      ),
    ]) {
      final finished = <String>[];
      var restoreOrders = <Map<String, dynamic>>[];
      final ch = MethodChannel(channelName);
      messenger.setMockMethodCallHandler(ch, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return [
              {'productId': '$tokenKey.pro_monthly', 'price': '¥12.00'},
            ];
          case 'restorePurchases':
            return restoreOrders;
          case 'finishTransaction':
          case 'acknowledgePurchase':
            finished.add('${(call.arguments as Map)[idKey]}');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(ch, null));

      final c = _Controller(
        channel: billingChannel,
        platform: platform,
        status: 'NONE',
      )
        ..activateOnRefresh = false
        ..accountUser = const AccountUserDto(id: 2);
      c.setStatus('NONE');

      final tokenA = c.storeTokenFor(1, apple: tokenKey == 'apple');
      final tokenB = c.storeTokenFor(2, apple: tokenKey == 'apple');

      await _pump(
        tester,
        c,
        size: const Size(390, 844),
        body: SingleChildScrollView(
          child: AiCurrentPlanCard(controller: c, showUsage: true),
        ),
      );
      c.billingService.listenForUpdates();

      const codec = StandardMethodCodec();
      final payloadA = {
        'status': 'purchased',
        'productId': '$tokenKey.pro_monthly',
        idKey: 'ord-A-$tokenKey',
        if (tokenKey == 'apple') 'signedTransaction': 'jws-A',
        'accountToken': tokenA.toUpperCase(),
      };
      await messenger.handlePlatformMessage(
        channelName,
        codec.encodeMethodCall(MethodCall('transactionUpdated', payloadA)),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(c.billingEvents, isEmpty, reason: channelName);
      expect(c.hasUnverifiedStoreOrders, isFalse, reason: channelName);
      expect(finished, isEmpty, reason: channelName);

      restoreOrders = [payloadA];
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复购买'));
      await tester.pumpAndSettle();
      expect(c.billingEvents, isEmpty, reason: channelName);
      expect(c.hasUnverifiedStoreOrders, isFalse, reason: channelName);
      expect(finished, isEmpty, reason: channelName);
      expect(
        find.text('这些订单属于其他账号，请登录购买时的账号后恢复。'),
        findsOneWidget,
        reason: channelName,
      );

      c.onVerifyApple = (_, _) async => throw StateError('交易与当前账号不匹配');
      c.onVerifyGoogle = (_, _, _) async => throw StateError('交易与当前账号不匹配');
      restoreOrders = [
        {
          'status': 'purchased',
          'productId': '$tokenKey.pro_monthly',
          idKey: 'ord-legacy-$tokenKey',
          if (tokenKey == 'apple') 'signedTransaction': 'jws-legacy',
        },
      ];
      await tester.tap(find.text('恢复购买'));
      await tester.pumpAndSettle();
      expect(c.hasUnverifiedStoreOrders, isFalse, reason: '$channelName legacy');
      expect(finished, isEmpty, reason: '$channelName legacy');
      expect(
        find.text('这些订单属于其他账号，请登录购买时的账号后恢复。'),
        findsOneWidget,
        reason: '$channelName legacy',
      );

      c.onVerifyApple = null;
      c.onVerifyGoogle = null;
      restoreOrders = [
        payloadA,
        {
          'status': 'purchased',
          'productId': '$tokenKey.pro_monthly',
          idKey: 'ord-B-$tokenKey',
          if (tokenKey == 'apple') 'signedTransaction': 'jws-B',
          'accountToken': tokenB.toUpperCase(),
        },
      ];
      await tester.tap(find.text('恢复购买'));
      await tester.pumpAndSettle();
      expect(finished, ['ord-B-$tokenKey'], reason: '$channelName B behind A');
      expect(c.hasUnverifiedStoreOrders, isFalse, reason: channelName);
      await _closeDialog(tester);
      c.billingService.dispose();
    }
  });

  testWidgets('round4 5: iOS startUpdates re-sent after account change and signed-out order not lost', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    const codec = StandardMethodCodec();
    var startUpdatesCalls = 0;
    final unfinished = <Map<String, dynamic>>[
      {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-A-handover',
        'signedTransaction': 'jws-A-handover',
        'accountToken': 'APPLE-ACCOUNT',
      },
    ];
    final finished = <String>[];
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'startUpdates':
          startUpdatesCalls++;
          for (final order in List.of(unfinished)) {
            scheduleMicrotask(() {
              unawaited(
                messenger.handlePlatformMessage(
                  'keytao/billing/apple',
                  codec.encodeMethodCall(
                    MethodCall('transactionUpdated', order),
                  ),
                  (_) {},
                ),
              );
            });
          }
          return null;
        case 'finishTransaction':
          final id = (call.arguments as Map)['transactionId'] as String;
          finished.add(id);
          unfinished.removeWhere((o) => o['transactionId'] == id);
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final c = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
      status: 'NONE',
    )
      ..activateOnRefresh = false
      ..accountUser = null
      ..aiEntitlement = null;

    await _pump(
      tester,
      c,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(controller: c, showUsage: true),
      ),
    );
    c.billingService.listenForUpdates();

    await messenger.handlePlatformMessage(
      'keytao/billing/apple',
      codec.encodeMethodCall(MethodCall('transactionUpdated', unfinished.first)),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(startUpdatesCalls, 0);
    expect(finished, isEmpty);

    c.accountUser = const AccountUserDto(id: 2);
    c.setStatus('NONE');
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(startUpdatesCalls, 1);
    expect(c.hasUnverifiedStoreOrders, isFalse);
    expect(finished, isEmpty);

    c.accountUser = const AccountUserDto(id: 1);
    c.setStatus('NONE');
    c.notifyListeners();
    await tester.pumpAndSettle();
    expect(startUpdatesCalls, 2);
    expect(finished, ['tx-A-handover']);
    expect(c.hasUnverifiedStoreOrders, isFalse);
    c.billingService.dispose();
  });

  testWidgets('round4 6: native pre-payment error and storekit_unverified never set lasting unverified state', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    late PlatformException nextError;
    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return const [
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          throw nextError;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final c = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
    )..activateOnRefresh = false;
    await _pump(tester, c, size: const Size(390, 844));

    nextError = PlatformException(code: 'storekit', message: '网络不可用');
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pumpAndSettle();
    expect(c.hasUnverifiedStoreOrders, isFalse);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNothing);
    expect(find.textContaining('网络不可用'), findsOneWidget);

    nextError = PlatformException(
      code: 'storekit_unverified',
      message: 'StoreKit could not verify the transaction locally.',
    );
    await tester.tap(find.text('通过 App Store 购买'));
    await tester.pumpAndSettle();
    expect(c.hasUnverifiedStoreOrders, isFalse);
    expect(find.textContaining('已支付的订单尚未完成验证'), findsNothing);
    expect(find.textContaining('App Store 本地验签未通过'), findsOneWidget);
    await _closeDialog(tester);
  });

  testWidgets('round4 7: rapid open, close, open always yields one purchase window', (
    tester,
  ) async {
    final c = _Controller(status: 'ACTIVE')..activateOnRefresh = false;
    await _pump(tester, c, body: const Center(child: Text('root')));
    final host = tester.element(find.byType(Scaffold).first);

    unawaited(showAiSubscriptionDialog(host, c));
    await tester.pump(const Duration(milliseconds: 60));
    Navigator.of(host).pop();
    await tester.pump(const Duration(milliseconds: 40));
    unawaited(showAiSubscriptionDialog(host, c));
    unawaited(showAiSubscriptionDialog(host, c));
    await tester.pump(const Duration(milliseconds: 60));
    unawaited(showAiSubscriptionDialog(host, c));
    await tester.pumpAndSettle();

    expect(find.byType(AiSubscriptionDialog), findsOneWidget);
    await _closeDialog(tester);
    expect(find.byType(AiSubscriptionDialog), findsNothing);
  });

  testWidgets('round4 walk: 200 fixed-seed walks with foreign orders, overlapping restore & verify-before-finish', (
    tester,
  ) async {
    final prevTimeout = aiBillingPurchaseTimeout;
    aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
    addTearDown(() => aiBillingPurchaseTimeout = prevTimeout);

    final messenger = tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');

    final storeUnfinished = <String, ({int owner, String product, String token})>{};
    final verifiedOnServer = <String>{};
    final finishedWithoutVerify = <String>[];
    final pendingPurchases = <({
      int account,
      String product,
      Completer<Map<String, dynamic>> completer,
    })>[];
    var restoreShouldFailStore = false;

    messenger.setMockMethodCallHandler(apple, (call) async {
      switch (call.method) {
        case 'loadProducts':
          return const [
            {'productId': 'apple.lite_monthly', 'price': '¥6.00'},
            {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          ];
        case 'purchase':
          final product = (call.arguments as Map)['productId'] as String;
          final comp = Completer<Map<String, dynamic>>();
          pendingPurchases.add((account: _walkAccount, product: product, completer: comp));
          return comp.future;
        case 'restorePurchases':
          if (restoreShouldFailStore) {
            throw StateError('ERR-ACCT-$_walkAccount-restore');
          }
          return [
            for (final e in storeUnfinished.entries)
              {
                'status': 'purchased',
                'productId': e.value.product,
                'transactionId': e.key,
                'signedTransaction': 'jws-${e.key}',
                'accountToken': e.value.token,
              },
          ];
        case 'finishTransaction':
          final id = (call.arguments as Map)['transactionId'] as String;
          if (!verifiedOnServer.contains(id)) {
            finishedWithoutVerify.add(id);
          }
          storeUnfinished.remove(id);
          return null;
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final c = _Controller(
      channel: BillingChannel.appStore,
      platform: BridgePlatform.ios,
      status: 'NONE',
    )..activateOnRefresh = false;

    final failIds = <String>{};
    c.onVerifyApple = (jws, plan) async {
      final orderId = jws.replaceFirst('jws-', '');
      final order = storeUnfinished[orderId];
      if (order != null && order.owner != c.accountUser?.id) {
        throw StateError('交易与当前账号不匹配');
      }
      if (failIds.contains(orderId)) {
        throw StateError('ERR-ACCT-${c.accountUser?.id}-verify');
      }
      verifiedOnServer.add(orderId);
    };

    await _pump(
      tester,
      c,
      size: const Size(390, 844),
      reducedMotion: true,
      body: SingleChildScrollView(
        child: AiCurrentPlanCard(controller: c, showUsage: true),
      ),
    );
    final host = tester.element(find.byType(Scaffold).first);
    final knownUnverified = <int, Set<String>>{1: <String>{}, 2: <String>{}};
    var dialogOpen = false;
    var orderCounter = 0;

    void checkInvariant(int walk, int step) {
      expect(
        finishedWithoutVerify,
        isEmpty,
        reason: 'finished without verification at walk=$walk step=$step',
      );
      final acct = c.accountUser?.id;
      final expectedMine = acct == null ? const <String>{} : knownUnverified[acct]!;
      final actualMine = c.unverifiedStoreOrdersFor(acct).map((o) => o.orderId).toSet();
      expect(
        actualMine,
        expectedMine,
        reason:
            'walk=$walk step=$step acct=$acct store=$storeUnfinished verified=$verifiedOnServer failIds=$failIds',
      );
      final expectedCount = expectedMine.isNotEmpty ? (dialogOpen ? 2 : 1) : 0;
      expect(
        find.textContaining('已支付的订单尚未完成验证'),
        findsNWidgets(expectedCount),
        reason: 'walk=$walk step=$step acct=$acct open=$dialogOpen',
      );
      for (final other in [1, 2]) {
        if (other != acct) {
          expect(
            find.textContaining('ERR-ACCT-$other'),
            findsNothing,
            reason: 'foreign error leaked at walk=$walk step=$step acct=$acct',
          );
        }
      }
    }

    for (var walk = 0; walk < 200; walk++) {
      final rng = Random(20261228 + walk);
      for (final item in pendingPurchases) {
        item.completer.complete({'status': 'cancelled', 'productId': item.product});
      }
      pendingPurchases.clear();
      if (dialogOpen) {
        final panes = find.byType(DialogPane);
        if (panes.evaluate().isNotEmpty) {
          Navigator.of(tester.element(panes.first)).pop();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
        }
        dialogOpen = false;
      }
      failIds.clear();
      restoreShouldFailStore = false;
      for (final acct in [1, 2]) {
        if (c.unverifiedStoreOrdersFor(acct).isNotEmpty) {
          c.accountUser = AccountUserDto(id: acct);
          _walkAccount = acct;
          c.setStatus('NONE');
          c.notifyListeners();
          await c.billingService.restorePurchases();
        }
        knownUnverified[acct]!.clear();
      }
      storeUnfinished.clear();
      verifiedOnServer.clear();
      c.accountUser = const AccountUserDto(id: 1);
      _walkAccount = 1;
      c.setStatus('NONE');
      c.claimError = null;
      c.notifyListeners();
      await tester.pump();

      if (rng.nextBool()) {
        final fId = 'foreign-${++orderCounter}';
        storeUnfinished[fId] = (
          owner: 2,
          product: 'apple.pro_monthly',
          token: c.storeTokenFor(2, apple: true).toUpperCase(),
        );
      }

      for (var step = 0; step < 6; step++) {
        final op = rng.nextInt(7);
        switch (op) {
          case 0:
            if (dialogOpen) {
              final panes = find.byType(DialogPane);
              if (panes.evaluate().isNotEmpty) {
                Navigator.of(tester.element(panes.first)).pop();
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 50));
              }
              dialogOpen = false;
            } else {
              unawaited(showAiSubscriptionDialog(host, c));
              await tester.pump();
              await tester.pump(const Duration(milliseconds: 50));
              dialogOpen =
                  find.byType(AiSubscriptionDialog).evaluate().isNotEmpty;
            }
          case 1:
            final target = [1, 2, null][rng.nextInt(3)];
            _walkAccount = target ?? 0;
            c.accountUser = target == null ? null : AccountUserDto(id: target);
            if (target == null) {
              c.aiEntitlement = null;
            } else {
              c.setStatus('NONE');
            }
            c.notifyListeners();
            await tester.pump();
          case 2:
            if (dialogOpen && c.accountUser != null) {
              final btn = find.descendant(
                of: find.byType(DialogPane),
                matching: find.ancestor(
                  of: find.text('通过 App Store 购买'),
                  matching: find.byType(AppButton),
                ),
              );
              if (btn.evaluate().isNotEmpty) {
                final onPress = tester.widget<AppButton>(btn.first).onPress;
                if (onPress != null) {
                  _walkAccount = c.accountUser!.id;
                  onPress();
                  await tester.pump();
                }
              }
            }
          case 3:
            if (pendingPurchases.isNotEmpty) {
              final item = pendingPurchases.removeAt(0);
              final kind = rng.nextInt(4);
              if (kind == 0 || kind == 1) {
                final id = 'ord-${++orderCounter}';
                final tok = c.storeTokenFor(item.account, apple: true).toUpperCase();
                storeUnfinished[id] = (
                  owner: item.account,
                  product: item.product,
                  token: tok,
                );
                if (kind == 1) failIds.add(id);
                item.completer.complete({
                  'status': 'purchased',
                  'productId': item.product,
                  'transactionId': id,
                  'signedTransaction': 'jws-$id',
                  'accountToken': tok,
                });
                if (c.accountUser?.id != item.account || kind == 1) {
                  knownUnverified[item.account]!.add(id);
                }
              } else if (kind == 2) {
                item.completer.complete({
                  'status': 'cancelled',
                  'productId': item.product,
                });
              } else {
                item.completer.completeError(
                  PlatformException(code: 'storekit', message: 'offline'),
                );
              }
              for (var i = 0; i < 8; i++) {
                await tester.pump(const Duration(milliseconds: 1));
              }
            }
          case 4:
            if (pendingPurchases.isNotEmpty) {
              await tester.pump(const Duration(milliseconds: 60));
            }
          case 5:
            if (c.accountUser != null) {
              final acct = c.accountUser!.id;
              _walkAccount = acct;
              restoreShouldFailStore = rng.nextInt(4) == 0;
              if (rng.nextBool()) failIds.clear();
              final scope = dialogOpen
                  ? find.byType(DialogPane)
                  : find.byType(AiCurrentPlanCard);
              final btns = find.descendant(
                of: scope,
                matching: find.ancestor(
                  of: find.text('恢复购买'),
                  matching: find.byType(AppButton),
                ),
              );
              final enabled = btns
                  .evaluate()
                  .map((e) => (e.widget as AppButton).onPress)
                  .whereType<VoidCallback>()
                  .toList();
              if (enabled.isNotEmpty) {
                enabled.first();
                for (var i = 0; i < 8; i++) {
                  await tester.pump(const Duration(milliseconds: 1));
                }
                if (!restoreShouldFailStore) {
                  for (final id in List.of(knownUnverified[acct]!)) {
                    if (!storeUnfinished.containsKey(id)) {
                      knownUnverified[acct]!.remove(id);
                    }
                  }
                  for (final e in storeUnfinished.entries) {
                    if (e.value.owner == acct && failIds.contains(e.key)) {
                      knownUnverified[acct]!.add(e.key);
                    }
                  }
                }
              }
            }
          case 6:
            if (c.accountUser != null && pendingPurchases.isEmpty) {
              final acct = c.accountUser!.id;
              c.claimError = rng.nextBool() ? 'ERR-ACCT-$acct-trial' : null;
              final scope = dialogOpen
                  ? find.byType(DialogPane)
                  : find.byType(AiCurrentPlanCard);
              final trialBtns = find.descendant(
                of: scope,
                matching: find.ancestor(
                  of: find.text('开启试用'),
                  matching: find.byType(AppButton),
                ),
              );
              final enabled = trialBtns
                  .evaluate()
                  .map((e) => (e.widget as AppButton).onPress)
                  .whereType<VoidCallback>()
                  .toList();
              if (enabled.isNotEmpty) {
                enabled.first();
                await tester.pump(const Duration(milliseconds: 1));
              }
              c.claimError = null;
            }
        }
        checkInvariant(walk, step);
      }
    }

    for (final item in pendingPurchases) {
      item.completer.complete({'status': 'cancelled', 'productId': item.product});
    }
    pendingPurchases.clear();
    c.accountUser = const AccountUserDto(id: 1);
    c.setStatus('NONE');
    c.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _closeDialog(tester);
  });
}

int _walkAccount = 1;

class _RestartVerifyCore implements RustLibApi {
  _RestartVerifyCore({required this.failVerify});
  final bool failVerify;
  final verified = <String>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiCoreFetchAiEntitlement) {
      return Future.value(
        jsonEncode({
          'status': 'NONE',
          'canClaimTrial': true,
          'trialDays': 3,
          'storeAccountTokens': {'apple': 'tok-a'},
          'plans': [
            {
              'tier': 'pro',
              'priceFen': 1200,
              'billingCycle': 'monthly',
              'slug': 'pro_monthly',
              'appleProductId': 'apple.pro_monthly',
              'googleProductId': 'google.pro_monthly',
              'dailyPredictLimit': 1200,
              'monthlyPredictLimit': 25000,
              'dailyTransformLimit': 80,
              'monthlyTransformLimit': 1200,
            },
          ],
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
            'bonus': {'predict': 0, 'transform': 0},
          },
        }),
      );
    }
    if (invocation.memberName == #crateApiCoreVerifyAppleIap) {
      final jws = invocation.namedArguments[#signedTransaction] as String;
      final slug = invocation.namedArguments[#planSlug] as String;
      verified.add('$jws:$slug');
      if (failVerify) {
        return Future<void>.error(StateError('restart verify failed'));
      }
      return Future<void>.value();
    }
    throw UnimplementedError('${invocation.memberName}');
  }
}

class _RestartStoreController extends ViewController {
  _RestartStoreController()
    : super(BridgePlatform.ios, appVersion: 'test', userRoot: '') {
    uiSettings = null;
    accountUser = const AccountUserDto(id: 1);
  }

  @override
  BillingChannel get billingChannel => BillingChannel.appStore;
}
