import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/plans.dart';
import 'package:keytao/src/ui/login.dart';
import 'package:material_ui/material_ui.dart';

import 'shots.dart';

class _PlansCore extends ShotCore {
  @override
  dynamic noSuchMethod(Invocation invocation) => switch (invocation.memberName) {
    #crateApiCoreGetAccountStats => Future.value(
      const AccountStatsDto(
        batchesCount: 36,
        pullRequestsCount: 412,
        submittedBatches: 2,
        publishedBatches: 31,
      ),
    ),
    _ => super.noSuchMethod(invocation),
  };
}

class _PlansController extends ShotController {
  _PlansController(
    super.platform, {
    this.channel = BillingChannel.direct,
  });

  final BillingChannel channel;

  @override
  BillingChannel get billingChannel => channel;

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {}

  @override
  Future<void> refreshAccountProfile() async {}

  @override
  Future<void> refreshAiEntitlement() async {}

  void signInPro() {
    accountUser = const AccountUserDto(
      id: 1,
      nickname: '键友',
      email: 'rime@example.invalid',
      level: AccountLevelDto(value: 3, name: '编辑', approvedCount: 412),
      badges: [
        AccountBadgeDto(key: 'sponsor', name: '赞助者'),
        AccountBadgeDto(key: 'admin', name: '管理员'),
      ],
    );
    aiEntitlement = _proEntitlement();
  }

  static AiEntitlementState _proEntitlement() => AiEntitlementState(
    jsonEncode({
      'status': 'ACTIVE',
      'tier': 'pro',
      'planName': '专业版 Pro',
      'expiresAt': '2027-01-18T12:00:00Z',
      'canClaimTrial': false,
      'trialDays': 3,
      'trialPredictTotal': 300,
      'trialTransformTotal': 20,
      'storeAccountTokens': {'apple': 'apple-tok', 'google': 'google-tok'},
      'plans': [
        for (final (tier, monthly, yearly, dp, mp, dt, mt) in const [
          ('lite', 600, 4900, 300, 6000, 20, 300),
          ('pro', 1200, 9900, 1200, 25000, 80, 1200),
          ('max', 2500, 19900, 3500, 80000, 250, 4000),
        ])
          for (final (cycle, price) in [('monthly', monthly), ('yearly', yearly)])
            {
              'tier': tier,
              'priceFen': price,
              'billingCycle': cycle,
              'slug': '${tier}_$cycle',
              'appleProductId': 'apple.${tier}_$cycle',
              'googleProductId': 'google.${tier}_$cycle',
              'dailyPredictLimit': dp,
              'monthlyPredictLimit': mp,
              'dailyTransformLimit': dt,
              'monthlyTransformLimit': mt,
            },
      ],
      'channels': {'redeemCode': true},
      'usage': {
        'remaining': {
          'dailyPredict': 932,
          'dailyTransform': 68,
          'monthlyPredict': 19158,
          'monthlyTransform': 986,
        },
        'limits': {
          'dailyPredict': 1200,
          'dailyTransform': 80,
          'monthlyPredict': 25000,
          'monthlyTransform': 1200,
        },
        'bonus': {'predict': 0, 'transform': 0},
      },
    }),
  );
}

void main() => shots((s) async {
  Future<void> closeOpenDialog() async {
    final dialogs = find.byType(DialogPane);
    if (dialogs.evaluate().isEmpty) return;
    Navigator.of(s.tester.element(dialogs.first)).pop();
    await s.settle();
  }

  // 1) Web purchase window (ai-plans) + yearly/redeem state.
  final direct = _PlansController(s.platform)..signInPro();
  await s.open(direct, page: AppPage.ai);
  final host = s.tester.element(find.byType(Navigator).first);
  unawaited(showAiSubscriptionDialog(host, direct));
  await s.settle();
  await s.shoot('ai-plans');

  await s.tap(find.bySemanticsLabel('年付'));
  await s.tap(find.byKey(const ValueKey('redeem-toggle')));
  await s.shoot('ai-plans-yearly');
  await closeOpenDialog();

  // 2) Signed-out purchase window (no fabricated prices).
  final signedOut = _PlansController(s.platform);
  await s.open(signedOut, page: AppPage.ai);
  unawaited(
    showAiSubscriptionDialog(
      s.tester.element(find.byType(Navigator).first),
      signedOut,
    ),
  );
  await s.settle();
  await s.shoot('ai-plans-signed-out');
  await closeOpenDialog();

  // 3) Store purchase window (phone only, matches prototype ai-store).
  if (s.phone) {
    final messenger = s.tester.binding.defaultBinaryMessenger;
    const apple = MethodChannel('keytao/billing/apple');
    var failCatalog = false;
    messenger.setMockMethodCallHandler(apple, (call) async {
      if (call.method == 'loadProducts') {
        if (failCatalog) {
          throw PlatformException(code: 'ERR', message: '无法连接 App Store');
        }
        return const [
          {'productId': 'apple.lite_monthly', 'price': '¥6.00'},
          {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
          {'productId': 'apple.max_monthly', 'price': '¥25.00'},
          {'productId': 'apple.lite_yearly', 'price': '¥49.00'},
          {'productId': 'apple.pro_yearly', 'price': '¥99.00'},
          {'productId': 'apple.max_yearly', 'price': '¥199.00'},
        ];
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

    final store = _PlansController(
      BridgePlatform.ios,
      channel: BillingChannel.appStore,
    )..signInPro();
    await s.open(store, page: AppPage.ai);
    unawaited(
      showAiSubscriptionDialog(
        s.tester.element(find.byType(Navigator).first),
        store,
      ),
    );
    await s.settle();
    await s.shoot('ai-store');
    await closeOpenDialog();

    failCatalog = true;
    final storeErr = _PlansController(
      BridgePlatform.ios,
      channel: BillingChannel.appStore,
    )..signInPro();
    await s.open(storeErr, page: AppPage.ai);
    unawaited(
      showAiSubscriptionDialog(
        s.tester.element(find.byType(Navigator).first),
        storeErr,
      ),
    );
    await s.settle();
    await s.shoot('ai-store-error');
    await closeOpenDialog();
  }

  // 4) 我的 account dialog embedding AiCurrentPlanCard.
  final me = _PlansController(s.platform)..signInPro();
  await s.open(me, page: AppPage.settings);
  unawaited(
    showAccountDialog(s.tester.element(find.byType(Navigator).first), me),
  );
  await s.settle();
  await s.shoot('account-me');
  await closeOpenDialog();

  // 5) Standalone hero AiCurrentPlanCard (collapsed & expanded).
  final heroCtrl = _PlansController(s.platform)..signInPro();
  await s.open(
    heroCtrl,
    home: AmbientGround(
      child: PageScaffold(
        title: 'AI 智能服务',
        children: [
          AiCurrentPlanCard(
            controller: heroCtrl,
            showUsage: true,
            showRefresh: true,
          ),
        ],
      ),
    ),
  );
  await s.shoot('plan-card-hero');
  await s.tap(find.byKey(const ValueKey('ai-quota-detail-toggle')));
  await s.shoot('plan-card-hero-expanded');
}, core: _PlansCore.new);
