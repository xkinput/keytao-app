import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/billing/billing_service.dart'
    show
        BillingChannel,
        StoreBillingService,
        StorePurchaseResult,
        StorePurchaseStatus,
        StoreRestoreReport,
        storeBillingRestoreTimeout;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/ai/plan_billing_state.dart'
    show
        AiBillingAction,
        AiBillingOutcome,
        aiBillingFlightOf,
        aiBillingPurchaseTimeout,
        runAiStoreRestore,
        runAiTrialClaim,
        storePurchaseOutcome;
import 'package:keytao/src/ui/features/ai/plans.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

String _tokenFor(int accountId, {required bool apple}) {
  final base = apple ? 'apple-acct' : 'play-acct';
  return '$base-$accountId';
}

String _entitlementJson(int accountId, {String status = 'NONE'}) {
  const quotas = {
    'dailyPredict': 300,
    'dailyTransform': 20,
    'monthlyPredict': 6000,
    'monthlyTransform': 300,
  };
  return jsonEncode({
    'status': status,
    'canClaimTrial': status == 'NONE',
    'trialDays': 3,
    'trialPredictTotal': 300,
    'trialTransformTotal': 20,
    'daysRemaining': 2,
    'planName': 'Pro',
    'storeAccountTokens': {
      'apple': _tokenFor(accountId, apple: true),
      'google': _tokenFor(accountId, apple: false),
    },
    'plans': [
      for (final (tier, monthly, yearly) in [
        ('lite', 600, 4900),
        ('pro', 1200, 9900),
        ('max', 2500, 19900),
      ])
        for (final (cycle, price) in [('monthly', monthly), ('yearly', yearly)])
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
    'usage': {
      'remaining': quotas,
      'limits': quotas,
      'bonus': {'predict': 0, 'transform': 0},
    },
  });
}

class _BillingMockCore implements RustLibApi {
  int Function()? currentAccountId;
  int fetchCalls = 0;
  bool failFetch = false;
  Future<void> Function(int accountId)? onFetchWait;
  Future<void> Function(String jws, String plan, int? accountId)? onVerifyApple;
  Future<void> Function(
    String token,
    String product,
    String plan,
    int? accountId,
  )?
  onVerifyGoogle;
  Future<String> Function(int? accountId)? onClaimTrial;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #crateApiCoreFetchAiEntitlement) {
      fetchCalls++;
      final acct = currentAccountId?.call() ?? 1;
      return () async {
        if (onFetchWait case final wait?) await wait(acct);
        if (failFetch) throw StateError('network offline');
        return _entitlementJson(acct);
      }();
    }
    if (invocation.memberName == #crateApiCoreClaimAiTrial) {
      final acct = currentAccountId?.call();
      if (onClaimTrial case final hook?) {
        return hook(acct);
      }
      return Future<String>.value('{}');
    }
    if (invocation.memberName == #crateApiCoreVerifyAppleIap) {
      final jws = invocation.namedArguments[#signedTransaction] as String;
      final plan = invocation.namedArguments[#planSlug] as String;
      final acct = currentAccountId?.call();
      if (onVerifyApple case final hook?) {
        return hook(jws, plan, acct);
      }
      return Future<void>.value();
    }
    if (invocation.memberName == #crateApiCoreVerifyGooglePlayPurchase) {
      final tok = invocation.namedArguments[#purchaseToken] as String;
      final prod = invocation.namedArguments[#productId] as String;
      final plan = invocation.namedArguments[#planSlug] as String;
      final acct = currentAccountId?.call();
      if (onVerifyGoogle case final hook?) {
        return hook(tok, prod, plan, acct);
      }
      return Future<void>.value();
    }
    throw UnimplementedError('${invocation.memberName}');
  }
}

class _OwnerTestController extends ViewController {
  _OwnerTestController({
    required this.channel,
    required BridgePlatform platform,
    int? initialAccount = 1,
    bool loadEntitlement = true,
  }) : super(platform, appVersion: 'test', userRoot: '') {
    uiSettings = null;
    accountUser = initialAccount == null
        ? null
        : AccountUserDto(id: initialAccount);
    if (initialAccount != null && loadEntitlement) {
      aiEntitlement = AiEntitlementState(_entitlementJson(initialAccount));
    }
  }

  final BillingChannel channel;
  final List<String> toasts = [];

  @override
  BillingChannel get billingChannel => channel;

  @override
  void showToast(String message) {
    toasts.add(message);
    super.showToast(message);
  }

  void directSwitch(int? target, {bool clearEntitlement = true}) {
    accountUser = target == null ? null : AccountUserDto(id: target);
    if (clearEntitlement) {
      aiEntitlement = null;
      aiEntitlementError = null;
    }
    notifyListeners();
  }
}

Future<void> _pumpApp(
  WidgetTester tester,
  _OwnerTestController controller, {
  Widget? body,
  Size size = const Size(390, 844),
}) async {
  tester.view
    ..physicalSize = size
    ..devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: controller.info.platform,
      scheme: UiColorSchemeDto.light,
      home: Scaffold(
        body:
            body ??
            SingleChildScrollView(
              child: AiCurrentPlanCard(
                controller: controller,
                showUsage: true,
              ),
            ),
      ),
    ),
  );
  await _drainUi(tester);
}

Future<void> _drainUi(WidgetTester tester, {int pumps = 8}) async {
  for (var i = 0; i < pumps; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _closeDialogs(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    final panes = find.byType(DialogPane);
    if (panes.evaluate().isEmpty) break;
    final nav = Navigator.of(tester.element(panes.first));
    if (!nav.canPop()) break;
    nav.pop();
    await _drainUi(tester, pumps: 12);
  }
}

Future<void> _sendTransactionUpdate(
  TestDefaultBinaryMessenger messenger,
  String channelName,
  Map<String, dynamic> payload,
) async {
  const codec = StandardMethodCodec();
  await messenger.handlePlatformMessage(
    channelName,
    codec.encodeMethodCall(MethodCall('transactionUpdated', payload)),
    (_) {},
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'finding 1a: purchase returning foreign order (token mismatch or legacy server reject) never claims 订阅已同步',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      final finished = <String>[];
      late Map<String, dynamic> nextPurchase;
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return const [
              {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
            ];
          case 'purchase':
            return nextPurchase;
          case 'finishTransaction':
            finished.add('${(call.arguments as Map)['transactionId']}');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 2,
      );
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        if (jws == 'jws-legacy-A' && acct != 1) {
          throw StateError('交易与当前账号不匹配');
        }
        credited[jws] = acct!;
      };

      await _pumpApp(tester, c);
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await tester.pumpAndSettle();

      // (1) Token mismatch: B taps Buy, native returns A's order token.
      nextPurchase = {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-foreign-tok',
        'signedTransaction': 'jws-foreign-tok',
        'accountToken': _tokenFor(1, apple: true).toUpperCase(),
      };
      await tester.tap(find.text('通过 App Store 购买'));
      await tester.pumpAndSettle();

      expect(credited, isEmpty);
      expect(finished, isEmpty);
      expect(c.unverifiedStoreOrdersFor(2), isEmpty);
      expect(c.toasts, isNot(contains('订阅已同步。')));
      expect(find.text('订阅已同步。'), findsNothing);
      expect(find.textContaining('其他账号'), findsOneWidget);

      // (2) Legacy missing-token order rejected by server as belonging to another account.
      nextPurchase = {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-legacy-A',
        'signedTransaction': 'jws-legacy-A',
      };
      await tester.tap(find.text('通过 App Store 购买'));
      await tester.pumpAndSettle();

      expect(credited, isEmpty);
      expect(finished, isEmpty);
      expect(c.unverifiedStoreOrdersFor(2), isEmpty);
      expect(c.toasts, isNot(contains('订阅已同步。')));
      expect(find.text('订阅已同步。'), findsNothing);
      expect(find.textContaining('其他账号'), findsOneWidget);

      await _closeDialogs(tester);
      c.billingService.dispose();
    },
  );

  testWidgets(
    'finding 1b: A->B->A during purchase sheet with null entitlement never hides paid order or lies',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      final finished = <String>[];
      var purchaseWait = Completer<Map<String, dynamic>>();
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return const [
              {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
            ];
          case 'purchase':
            return purchaseWait.future;
          case 'finishTransaction':
            finished.add('${(call.arguments as Map)['transactionId']}');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
      );
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      var failVerify = true;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        if (failVerify) throw StateError('server unreachable');
        credited[jws] = acct!;
      };

      await _pumpApp(tester, c);
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await tester.pumpAndSettle();

      // Case 1: A starts buy -> A->B->A while sheet open, A's entitlement is null & server offline.
      await tester.tap(find.text('通过 App Store 购买'));
      await tester.pump();
      core.failFetch = true;
      c.directSwitch(2, clearEntitlement: true);
      await tester.pump();
      c.directSwitch(1, clearEntitlement: true);
      await tester.pump();
      expect(c.aiEntitlement, isNull);

      purchaseWait.complete({
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-aba-offline',
        'signedTransaction': 'jws-aba-offline',
        'accountToken': _tokenFor(1, apple: true).toUpperCase(),
      });
      await _drainUi(tester);

      expect(credited, isEmpty);
      expect(finished, isEmpty);
      expect(c.toasts, isNot(contains('订阅已同步。')));
      expect(find.text('订阅已同步。'), findsNothing);
      expect(
        c.unverifiedStoreOrdersFor(1).map((o) => o.orderId),
        contains('tx-aba-offline'),
      );
      expect(c.hasUnverifiedStoreOrders, isTrue);
      expect(find.textContaining('已支付的订单尚未完成验证'), findsAtLeastNWidgets(1));
      expect(find.textContaining('恢复购买'), findsAtLeastNWidgets(1));

      // Case 2: A starts buy -> A->B->A while sheet open, A's entitlement is null, server online.
      c.clearUnverifiedStoreOrder(1, 'tx-aba-offline');
      c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
      c.notifyListeners();
      await tester.pumpAndSettle();
      purchaseWait = Completer<Map<String, dynamic>>();
      failVerify = false;
      core.failFetch = true; // entitlement stays null even on refresh attempt
      await tester.tap(find.text('通过 App Store 购买'));
      await tester.pump();
      c.directSwitch(2, clearEntitlement: true);
      await tester.pump();
      c.directSwitch(1, clearEntitlement: true);
      await tester.pump();
      expect(c.aiEntitlement, isNull);

      purchaseWait.complete({
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-aba-online',
        'signedTransaction': 'jws-aba-online',
        'accountToken': _tokenFor(1, apple: true),
      });
      await _drainUi(tester);

      expect(credited['jws-aba-online'], 1);
      expect(finished, ['tx-aba-online']);
      expect(c.hasUnverifiedStoreOrders, isFalse);

      await _closeDialogs(tester);
      c.billingService.dispose();
    },
  );

  testWidgets(
    'finding 2: restore when entitlement is null loads it first, and when offline never calls own order foreign',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      var restoreNativeCalls = 0;
      final finished = <String>[];
      final storeOrders = [
        {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-own-1',
          'signedTransaction': 'jws-own-1',
          'accountToken': _tokenFor(1, apple: true).toUpperCase(),
        },
      ];
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return const [
              {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
            ];
          case 'restorePurchases':
            restoreNativeCalls++;
            return List<Map<String, dynamic>>.from(storeOrders);
          case 'finishTransaction':
            final id = (call.arguments as Map)['transactionId'] as String;
            finished.add(id);
            storeOrders.removeWhere((o) => o['transactionId'] == id);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
        loadEntitlement: false,
      );
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        credited[jws] = acct!;
      };
      c.markUnverifiedStoreOrder(
        1,
        orderId: 'tx-own-1',
        productId: 'apple.pro_monthly',
      );

      // (a) Offline: entitlement load fails -> restore stops before judging any order.
      core.failFetch = true;
      await _pumpApp(tester, c);
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await tester.pumpAndSettle();
      expect(c.aiEntitlement, isNull);

      await tester.tap(
        find
            .descendant(of: find.byType(DialogPane), matching: find.text('恢复购买'))
            .first,
      );
      await tester.pumpAndSettle();

      expect(restoreNativeCalls, 0);
      expect(credited, isEmpty);
      expect(finished, isEmpty);
      expect(c.hasUnverifiedStoreOrders, isTrue);
      expect(find.textContaining('其他账号'), findsNothing);
      expect(find.text('无法核对当前账号状态，请稍后重试。'), findsOneWidget);

      // (b) Online: entitlement was still null -> restore loads entitlement first, then restores own order.
      core.failFetch = false;
      expect(c.aiEntitlement, isNull);
      await tester.tap(
        find
            .descendant(of: find.byType(DialogPane), matching: find.text('恢复购买'))
            .first,
      );
      await tester.pumpAndSettle();

      expect(restoreNativeCalls, 1);
      expect(credited['jws-own-1'], 1);
      expect(finished, ['tx-own-1']);
      expect(c.hasUnverifiedStoreOrders, isFalse);
      expect(find.textContaining('其他账号'), findsNothing);

      await _closeDialogs(tester);
      c.billingService.dispose();
    },
  );

  testWidgets(
    'finding 3: direct A->B(null)->A resets listenForUpdates immediately and re-sends startUpdates for A',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      var startUpdatesCalls = 0;
      final finished = <String>[];
      final unfinished = <Map<String, dynamic>>[];

      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'startUpdates':
            startUpdatesCalls++;
            for (final order in List.of(unfinished)) {
              scheduleMicrotask(() {
                unawaited(_sendTransactionUpdate(messenger, 'keytao/billing/apple', order));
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

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
        loadEntitlement: true,
      );
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        credited[jws] = acct!;
      };

      c.billingService.listenForUpdates();
      await tester.pumpAndSettle();
      expect(startUpdatesCalls, 1);

      // Direct switch A -> B without signing out; B's entitlement fails (remains null).
      core.failFetch = true;
      c.directSwitch(2, clearEntitlement: true);
      await tester.pumpAndSettle();

      // Delayed iOS order for A arrives while B has null entitlement.
      final delayedA = {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-delayed-A',
        'signedTransaction': 'jws-delayed-A',
        'accountToken': _tokenFor(1, apple: true),
      };
      unfinished.add(delayedA);
      await _sendTransactionUpdate(messenger, 'keytao/billing/apple', delayedA);
      await tester.pumpAndSettle();
      expect(credited, isEmpty);
      expect(finished, isEmpty);
      expect(c.unverifiedStoreOrdersFor(2), isEmpty);

      // Direct switch B -> A with A's entitlement loaded -> MUST send startUpdates again!
      core.failFetch = false;
      c.accountUser = const AccountUserDto(id: 1);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
      c.notifyListeners();
      await tester.pumpAndSettle();

      expect(startUpdatesCalls, 2);
      expect(credited['jws-delayed-A'], 1);
      expect(finished, ['tx-delayed-A']);
      expect(c.hasUnverifiedStoreOrders, isFalse);
      c.billingService.dispose();
    },
  );

  testWidgets(
    'finding 4: two overlapping restores by two accounts for one legacy order do not share _verifying',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      final finished = <String>[];
      var legacyOrder = {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-legacy-shared',
        'signedTransaction': 'jws-legacy-shared',
      };
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'restorePurchases':
            return [legacyOrder];
          case 'finishTransaction':
            finished.add('${(call.arguments as Map)['transactionId']}');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 2,
      );
      final store = c.billingService as StoreBillingService;
      core.currentAccountId = () => c.accountUser?.id ?? 0;

      // Direction 1: B starts slow verify (owner is A), A switches in and restores while B is in flight.
      final verifyB = Completer<void>();
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        if (acct == 2) {
          await verifyB.future;
          throw StateError('交易与当前账号不匹配');
        }
        credited[jws] = acct!;
      };

      final restoreB = store.restorePurchasesDetailed();
      await tester.pump();

      c.accountUser = const AccountUserDto(id: 1);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
      c.notifyListeners();

      final restoreA = store.restorePurchasesDetailed();
      await tester.pump();
      verifyB.complete();
      final reportA = await restoreA;
      final reportB = await restoreB;

      expect(reportA.restored, 1);
      expect(reportA.foreign, 0);
      expect(credited['jws-legacy-shared'], 1);
      expect(finished, ['tx-legacy-shared']);
      expect(reportB.restored, 0);
      expect(reportB.foreign, 1);

      // Direction 2: A starts slow verify on a fresh legacy order, B switches in and restores while A is in flight -> B must NOT get restored=1.
      legacyOrder = {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-legacy-shared-2',
        'signedTransaction': 'jws-legacy-shared-2',
      };
      finished.clear();
      credited.clear();
      final verifyA = Completer<void>();
      core.onVerifyApple = (jws, plan, acct) async {
        if (acct == 1) {
          await verifyA.future;
          credited[jws] = 1;
          return;
        }
        throw StateError('交易与当前账号不匹配');
      };

      final restoreA2 = store.restorePurchasesDetailed();
      await tester.pump();

      c.accountUser = const AccountUserDto(id: 2);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(2));
      c.notifyListeners();

      final restoreB2 = store.restorePurchasesDetailed();
      await tester.pump();
      verifyA.complete();
      final reportB2 = await restoreB2;
      final reportA2 = await restoreA2;

      expect(reportB2.restored, 0);
      expect(reportB2.foreign, 1);
      expect(reportA2.restored, 1);
      expect(credited['jws-legacy-shared-2'], 1);
      c.billingService.dispose();
    },
  );

  testWidgets(
    'entitlement: one shared load for concurrent delayed orders, slow load + switch, failing load + retry, stale old-account entitlement after switch',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      var startUpdatesCalls = 0;
      var purchaseNativeCalls = 0;
      final finished = <String>[];
      final unfinished = <Map<String, dynamic>>[];

      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'startUpdates':
            startUpdatesCalls++;
            for (final o in List.of(unfinished)) {
              scheduleMicrotask(() {
                unawaited(_sendTransactionUpdate(messenger, 'keytao/billing/apple', o));
              });
            }
            return null;
          case 'purchase':
            purchaseNativeCalls++;
            return {'status': 'cancelled'};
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

      // (1) Not loaded + 3 concurrent delayed orders -> ONE shared entitlement fetch.
      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
        loadEntitlement: false,
      );
      final store = c.billingService as StoreBillingService;
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final fetchGate = Completer<void>();
      core.onFetchWait = (_) => fetchGate.future;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        credited[jws] = acct!;
      };

      store.listenForUpdates();
      for (final id in ['tx-1', 'tx-2', 'tx-3']) {
        unawaited(
          _sendTransactionUpdate(messenger, 'keytao/billing/apple', {
            'status': 'purchased',
            'productId': 'apple.pro_monthly',
            'transactionId': id,
            'signedTransaction': 'jws-$id',
            'accountToken': _tokenFor(1, apple: true),
          }),
        );
      }
      await tester.pump();
      expect(core.fetchCalls, 1);
      fetchGate.complete();
      await tester.pumpAndSettle();
      expect(finished.toSet(), {'tx-1', 'tx-2', 'tx-3'});
      expect(credited.length, 3);

      // (2) Slow entitlement load + switch A -> B mid-load -> stale A response discarded.
      core.fetchCalls = 0;
      finished.clear();
      credited.clear();
      c.directSwitch(1, clearEntitlement: true);
      final slowA = Completer<void>();
      core.onFetchWait = (acct) async {
        if (acct == 1) await slowA.future;
      };
      unawaited(
        _sendTransactionUpdate(messenger, 'keytao/billing/apple', {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-slow-switch',
          'signedTransaction': 'jws-slow-switch',
          'accountToken': _tokenFor(1, apple: true),
        }),
      );
      await tester.pump();
      c.directSwitch(2, clearEntitlement: true);
      slowA.complete();
      await tester.pumpAndSettle();
      expect(credited, isEmpty);
      expect(finished, isEmpty);
      expect(c.aiEntitlement, isNull);

      // (3) Failing entitlement load -> purchase does not start; delayed order stays unfinished
      //     and is replayed via startUpdates as soon as entitlement loads.
      core.onFetchWait = null;
      core.failFetch = true;
      c.directSwitch(1, clearEntitlement: true);
      await tester.pumpAndSettle();
      final updatesBefore = startUpdatesCalls;
      try {
        await store.purchase('apple.pro_monthly');
      } catch (_) {}
      expect(purchaseNativeCalls, 0);

      final delayedOffline = {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-offline-retry',
        'signedTransaction': 'jws-offline-retry',
        'accountToken': _tokenFor(1, apple: true),
      };
      unfinished.add(delayedOffline);
      await _sendTransactionUpdate(
        messenger,
        'keytao/billing/apple',
        delayedOffline,
      );
      await tester.pumpAndSettle();
      expect(finished, isEmpty);
      expect(c.unverifiedStoreOrdersFor(1), isEmpty);

      core.failFetch = false;
      await c.refreshAiEntitlement();
      await tester.pumpAndSettle();
      expect(startUpdatesCalls, greaterThan(updatesBefore));
      expect(finished, ['tx-offline-retry']);
      expect(credited['jws-offline-retry'], 1);

      // (4) Entitlement still holds old account A right after direct switch to B without clearing:
      //     B must NOT read A's entitlement/token, and must load B's own entitlement instead.
      finished.clear();
      credited.clear();
      c.accountUser = const AccountUserDto(id: 1);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
      c.notifyListeners();
      // Switch to B WITHOUT clearing aiEntitlement!
      c.accountUser = const AccountUserDto(id: 2);
      expect(c.aiEntitlementFor(2), isNull);
      await _sendTransactionUpdate(messenger, 'keytao/billing/apple', {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-of-A-after-stale-switch',
        'signedTransaction': 'jws-of-A-after-stale-switch',
        'accountToken': _tokenFor(1, apple: true),
      });
      await tester.pumpAndSettle();
      expect(credited, isEmpty);
      expect(finished, isEmpty);
      expect(c.unverifiedStoreOrdersFor(2), isEmpty);
      c.billingService.dispose();
    },
  );

  testWidgets(
    'purchase with switch to B, to nobody, and double events for same account+order',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      var purchaseWait = Completer<Map<String, dynamic>>();
      final finished = <String>[];
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return const [
              {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
            ];
          case 'purchase':
            return purchaseWait.future;
          case 'finishTransaction':
            finished.add('${(call.arguments as Map)['transactionId']}');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
      );
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      var verifyCalls = 0;
      Completer<void>? verifyGate;
      core.onVerifyApple = (jws, plan, acct) async {
        verifyCalls++;
        if (verifyGate case final g?) await g.future;
      };

      await _pumpApp(tester, c);
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await tester.pumpAndSettle();

      // (1) Switch A -> B while native sheet is open.
      await tester.tap(find.text('通过 App Store 购买'));
      await tester.pump();
      c.directSwitch(2, clearEntitlement: true);
      await tester.pump();
      purchaseWait.complete({
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-switch-B',
        'signedTransaction': 'jws-switch-B',
        'accountToken': _tokenFor(1, apple: true),
      });
      await _drainUi(tester);
      expect(verifyCalls, 0);
      expect(finished, isEmpty);
      expect(c.unverifiedStoreOrdersFor(1).map((o) => o.orderId), ['tx-switch-B']);
      expect(c.unverifiedStoreOrdersFor(2), isEmpty);
      expect(find.text('订阅已同步。'), findsNothing);

      // (2) Switch A -> nobody (signed out) while native sheet is open.
      c.clearUnverifiedStoreOrder(1, 'tx-switch-B');
      c.accountUser = const AccountUserDto(id: 1);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
      c.notifyListeners();
      await tester.pumpAndSettle();
      purchaseWait = Completer<Map<String, dynamic>>();
      await tester.tap(find.text('通过 App Store 购买'));
      await tester.pump();
      c.directSwitch(null, clearEntitlement: true);
      await tester.pump();
      purchaseWait.complete({
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-switch-nobody',
        'signedTransaction': 'jws-switch-nobody',
        'accountToken': _tokenFor(1, apple: true),
      });
      await _drainUi(tester);
      expect(verifyCalls, 0);
      expect(finished, isEmpty);
      expect(
        c.unverifiedStoreOrdersFor(1).map((o) => o.orderId),
        ['tx-switch-nobody'],
      );
      expect(find.text('订阅已同步。'), findsNothing);

      // Return to A -> persistent unverified banner visible.
      c.accountUser = const AccountUserDto(id: 1);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
      c.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.textContaining('已支付的订单尚未完成验证'), findsAtLeastNWidgets(1));

      // (3) Double events for same (account, order): verified once, finished once.
      c.clearUnverifiedStoreOrder(1, 'tx-switch-nobody');
      c.billingService.listenForUpdates();
      verifyGate = Completer<void>();
      final dup = {
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-dup-1',
        'signedTransaction': 'jws-dup-1',
        'accountToken': _tokenFor(1, apple: true),
      };
      unawaited(_sendTransactionUpdate(messenger, 'keytao/billing/apple', dup));
      unawaited(_sendTransactionUpdate(messenger, 'keytao/billing/apple', dup));
      await tester.pump();
      verifyGate.complete();
      await tester.pumpAndSettle();
      expect(verifyCalls, 1);
      expect(finished, ['tx-dup-1']);

      await _closeDialogs(tester);
      c.billingService.dispose();
    },
  );

  testWidgets(
    'random walk: 320 runs (160 iOS + 160 Play) covering null/slow/failing/never-answering/late entitlement & store restore, superseded refresh, direct switches, legacy orders, slow verify',
    (tester) async {
      final prevTimeout = aiBillingPurchaseTimeout;
      final prevEntTimeout = aiEntitlementFetchTimeout;
      final prevRestoreTimeout = storeBillingRestoreTimeout;
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      aiEntitlementFetchTimeout = const Duration(milliseconds: 30);
      storeBillingRestoreTimeout = const Duration(milliseconds: 50);
      addTearDown(() {
        aiBillingPurchaseTimeout = prevTimeout;
        aiEntitlementFetchTimeout = prevEntTimeout;
        storeBillingRestoreTimeout = prevRestoreTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      final violations = <String, int>{
        'F1_sync_lie_or_hidden_paid': 0,
        'F2_false_foreign_on_null_or_own': 0,
        'F3_delayed_hidden_after_aba': 0,
        'F4_legacy_verifying_collision': 0,
        'hung_flight': 0,
        'unknown_corrupted': 0,
        'late_order_dropped': 0,
        'superseded_wait_failed': 0,
        'double_credit': 0,
        'wrong_account': 0,
        'finish_before_verify': 0,
      };
      final sampleViolations = <String>[];

      void record(String kind, String detail) {
        violations[kind] = (violations[kind] ?? 0) + 1;
        if (sampleViolations.length < 12) {
          sampleViolations.add('[$kind] $detail');
        }
      }

      var totalSteps = 0;
      var neverAnswerEvents = 0;
      var lateAnswerEvents = 0;
      var supersededEvents = 0;

      for (var run = 0; run < 320; run++) {
        final isIos = run < 160;
        final rng = Random(20261227 + run * 97);
        final channelName =
            isIos ? 'keytao/billing/apple' : 'keytao/billing/google';
        final billingChannel =
            isIos ? BillingChannel.appStore : BillingChannel.googlePlay;
        final platform = isIos ? BridgePlatform.ios : BridgePlatform.android;
        final productPrefix = isIos ? 'apple' : 'google';
        final idKey = isIos ? 'transactionId' : 'purchaseToken';
        final finishMethod =
            isIos ? 'finishTransaction' : 'acknowledgePurchase';

        // Ground truth for this run.
        final storeOrders =
            <
              String,
              ({int owner, String product, String? token, bool legacy})
            >{};
        final credited = <String, int>{};
        final verifiedConfirmed = <String>{};
        final finishedOrders = <String>{};
        var startUpdatesCalls = 0;
        var orderSeq = 0;
        var currentVerifyFail = false;
        var allowSlow = true;

        final pendingVerifies =
            <({String orderId, int callerAcct, Completer<void> gate})>[];
        final pendingFetches = <({int acct, Completer<void> gate})>[];

        final c = _OwnerTestController(
          channel: billingChannel,
          platform: platform,
          initialAccount: 1,
          loadEntitlement: rng.nextBool(),
        );
        core.currentAccountId = () => c.accountUser?.id ?? 0;
        core.failFetch = false;
        core.onFetchWait = (acct) {
          if (allowSlow && rng.nextInt(3) == 0) {
            final g = Completer<void>();
            pendingFetches.add((acct: acct, gate: g));
            return g.future;
          }
          return Future<void>.value();
        };

        Future<void> handleVerify(String orderId, int? callerAcct) async {
          final wasConfirmedBeforeCall = verifiedConfirmed.contains(orderId);
          final order = storeOrders[orderId];
          final slow = allowSlow && rng.nextInt(3) == 0;
          if (slow) {
            final g = Completer<void>();
            pendingVerifies.add((
              orderId: orderId,
              callerAcct: callerAcct ?? 0,
              gate: g,
            ));
            await g.future;
          }
          final expectedOwner = order?.owner ?? credited[orderId];
          if (expectedOwner == null) {
            throw StateError('order missing');
          }
          if (callerAcct != expectedOwner) {
            throw StateError('交易与当前账号不匹配');
          }
          if (currentVerifyFail) {
            throw StateError('verify offline');
          }
          if (wasConfirmedBeforeCall) {
            record(
              'double_credit',
              'run=$run order=$orderId re-verified for owner=$expectedOwner after client already confirmed',
            );
          }
          if (credited.containsKey(orderId) && credited[orderId] != expectedOwner) {
            record(
              'wrong_account',
              'run=$run order=$orderId credited to ${credited[orderId]} vs $expectedOwner',
            );
          }
          credited[orderId] = expectedOwner;
          verifiedConfirmed.add(orderId);
        }

        core.onVerifyApple = (jws, plan, acct) =>
            handleVerify(jws.replaceFirst('jws-', ''), acct);
        core.onVerifyGoogle = (tok, prod, plan, acct) =>
            handleVerify(tok, acct);

        Map<String, dynamic> makePayload(
          String id,
          ({int owner, String product, String? token, bool legacy}) o,
        ) => {
          'status': 'purchased',
          'productId': o.product,
          idKey: id,
          if (isIos) 'signedTransaction': 'jws-$id',
          if (o.token != null) 'accountToken': o.token,
        };

        Completer<Map<String, dynamic>>? activePurchase;
        Completer<List<Map<String, dynamic>>>? nextRestoreGate;
        final ch = MethodChannel(channelName);
        messenger.setMockMethodCallHandler(ch, (call) async {
          switch (call.method) {
            case 'loadProducts':
              return [
                {'productId': '$productPrefix.pro_monthly', 'price': '¥12.00'},
              ];
            case 'startUpdates':
              startUpdatesCalls++;
              for (final entry in List.of(storeOrders.entries)) {
                scheduleMicrotask(() {
                  unawaited(
                    _sendTransactionUpdate(
                      messenger,
                      channelName,
                      makePayload(entry.key, entry.value),
                    ),
                  );
                });
              }
              return null;
            case 'purchase':
              activePurchase = Completer<Map<String, dynamic>>();
              return activePurchase!.future;
            case 'restorePurchases':
              if (nextRestoreGate case final gate?) {
                nextRestoreGate = null;
                return gate.future;
              }
              return [
                for (final e in storeOrders.entries) makePayload(e.key, e.value),
              ];
            case 'finishTransaction':
            case 'acknowledgePurchase':
              if (call.method != finishMethod) return null;
              final id = (call.arguments as Map)[idKey] as String;
              if (!credited.containsKey(id)) {
                record(
                  'finish_before_verify',
                  'run=$run finished $id before server credited',
                );
              }
              finishedOrders.add(id);
              storeOrders.remove(id);
              return null;
            default:
              return null;
          }
        });

        final store = c.billingService as StoreBillingService;
        store.listenForUpdates();
        await tester.pump();

        Future<void> drainPending() async {
          final prevSlow = allowSlow;
          allowSlow = false;
          try {
            for (var round = 0; round < 20; round++) {
              var progressed = false;
              if (pendingFetches.isNotEmpty) {
                for (final f in List.of(pendingFetches)) {
                  if (!f.gate.isCompleted) f.gate.complete();
                }
                pendingFetches.clear();
                progressed = true;
              }
              if (pendingVerifies.isNotEmpty) {
                for (final v in List.of(pendingVerifies)) {
                  if (!v.gate.isCompleted) v.gate.complete();
                }
                pendingVerifies.clear();
                progressed = true;
              }
              await tester.pump();
              if (!progressed &&
                  pendingFetches.isEmpty &&
                  pendingVerifies.isEmpty) {
                break;
              }
            }
          } finally {
            allowSlow = prevSlow;
          }
        }

        // Run 24 steps per walk.
        for (var step = 0; step < 24; step++) {
          totalSteps++;
          final op = rng.nextInt(12);
          switch (op) {
            case 0: // Direct account switch (no sign-out) or sign-out, optionally keeping/clearing entitlement
              final target = [1, 2, null][rng.nextInt(3)];
              final clearEnt = rng.nextInt(4) != 0; // 25% stale old entitlement
              core.failFetch = rng.nextInt(3) == 0;
              c.directSwitch(target, clearEntitlement: clearEnt);
              if (target != null && !core.failFetch && rng.nextBool()) {
                c.aiEntitlement = AiEntitlementState(_entitlementJson(target));
                c.notifyListeners();
              }
              await tester.pump();

            case 1: // Purchase flow (including A->B, A->nobody, A->B->A, foreign return, legacy return, cancel, pending)
              if (c.accountUser != null && activePurchase == null) {
                final startAcct = c.accountUser!.id;
                final hadToken = c.aiEntitlement != null;
                if (!hadToken && !core.failFetch && rng.nextBool()) {
                  c.aiEntitlement = AiEntitlementState(
                    _entitlementJson(startAcct),
                  );
                  c.notifyListeners();
                }
                final product = '$productPrefix.pro_monthly';
                final outcomeFuture = () async {
                  try {
                    return await store.purchase(product);
                  } catch (e) {
                    return e;
                  }
                }();
                await tester.pump();
                if (activePurchase == null) {
                  await drainPending();
                }

                if (activePurchase != null) {
                  // Optionally switch while sheet is open: A->B, A->nobody, or A->B->A (with null ent!)
                  final switchMode = rng.nextInt(5);
                  if (switchMode == 1) {
                    c.directSwitch(startAcct == 1 ? 2 : 1, clearEntitlement: true);
                  } else if (switchMode == 2) {
                    c.directSwitch(null, clearEntitlement: true);
                  } else if (switchMode == 3) {
                    c.directSwitch(startAcct == 1 ? 2 : 1, clearEntitlement: true);
                    await tester.pump();
                    core.failFetch = rng.nextBool();
                    c.directSwitch(startAcct, clearEntitlement: true);
                  }
                  await tester.pump();

                  final returnMode = rng.nextInt(6);
                  if (returnMode == 0) {
                    activePurchase!.complete({'status': 'cancelled'});
                    allowSlow = false;
                    await drainPending();
                    await outcomeFuture;
                    allowSlow = true;
                  } else if (returnMode == 1) {
                    activePurchase!.complete({'status': 'pending'});
                    allowSlow = false;
                    await drainPending();
                    await outcomeFuture;
                    allowSlow = true;
                  } else if (returnMode == 2) {
                    // Foreign order returned to buyer!
                    final other = startAcct == 1 ? 2 : 1;
                    final id = 'ord-$run-${++orderSeq}';
                    final legacy = rng.nextBool();
                    final order = (
                      owner: other,
                      product: product,
                      token: legacy ? null : _tokenFor(other, apple: isIos),
                      legacy: legacy,
                    );
                    storeOrders[id] = order;
                    currentVerifyFail = false;
                    activePurchase!.complete(makePayload(id, order));
                    await tester.pump();
                    allowSlow = false;
                    await drainPending();
                    final res = await outcomeFuture;
                    allowSlow = true;
                    final claimedVerified =
                        (res is Map && res['status'] == 'purchased') ||
                        (res is StorePurchaseResult &&
                            res.status == StorePurchaseStatus.verified);
                    if (claimedVerified) {
                      record(
                        'F1_sync_lie_or_hidden_paid',
                        'run=$run step=$step foreign order claimed verified to acct=$startAcct',
                      );
                    }
                    if ((!legacy || switchMode == 0 || switchMode == 3) &&
                        c
                            .unverifiedStoreOrdersFor(startAcct)
                            .any((o) => o.orderId == id)) {
                      record(
                        'wrong_account',
                        'run=$run step=$step foreign order $id (legacy=$legacy switch=$switchMode) marked under $startAcct',
                      );
                    }
                  } else {
                    // Own paid order!
                    final id = 'ord-$run-${++orderSeq}';
                    final legacy = rng.nextInt(4) == 0;
                    final order = (
                      owner: startAcct,
                      product: product,
                      token: legacy ? null : _tokenFor(startAcct, apple: isIos),
                      legacy: legacy,
                    );
                    storeOrders[id] = order;
                    currentVerifyFail = rng.nextBool();
                    activePurchase!.complete(makePayload(id, order));
                    await tester.pump();
                    allowSlow = false;
                    await drainPending();
                    final res = await outcomeFuture;
                    allowSlow = true;
                    final wasCredited = credited[id] == startAcct;
                    final wasMarked = c
                        .unverifiedStoreOrdersFor(startAcct)
                        .any((o) => o.orderId == id);
                    if (!wasCredited && !wasMarked) {
                      record(
                        'F1_sync_lie_or_hidden_paid',
                        'run=$run step=$step paid order $id of acct=$startAcct neither credited nor marked (switchMode=$switchMode)',
                      );
                    }
                    final claimedVerified =
                        (res is Map && res['status'] == 'purchased') ||
                        (res is StorePurchaseResult &&
                            res.status == StorePurchaseStatus.verified);
                    if (!wasCredited && claimedVerified) {
                      record(
                        'F1_sync_lie_or_hidden_paid',
                        'run=$run step=$step uncredited order $id claimed verified',
                      );
                    }
                  }
                  activePurchase = null;
                } else {
                  allowSlow = false;
                  await drainPending();
                  await outcomeFuture;
                  allowSlow = true;
                }
              }

            case 2: // Restore (possibly while entitlement is null or failing!)
              if (c.accountUser != null) {
                final acct = c.accountUser!.id;
                final entWasNull = c.aiEntitlement == null;
                core.failFetch = rng.nextBool();
                currentVerifyFail = rng.nextBool();
                final ownOrdersBefore = {
                  for (final e in storeOrders.entries)
                    if (e.value.owner == acct) e.key,
                };
                final reportFuture = store
                    .restorePurchasesDetailed()
                    .then<StoreRestoreReport?>((r) => r, onError: (_) => null);
                await tester.pump();
                allowSlow = false;
                await drainPending();
                final report = await reportFuture;
                allowSlow = true;
                if (report != null) {
                  if (entWasNull && core.failFetch && report.foreign > 0) {
                    record(
                      'F2_false_foreign_on_null_or_own',
                      'run=$run step=$step offline/null entitlement reported foreign=${report.foreign}',
                    );
                  }
                  if (ownOrdersBefore.isNotEmpty &&
                      report.restored == 0 &&
                      report.failed == 0 &&
                      report.foreign > 0 &&
                      c.accountUser?.id == acct) {
                    record(
                      'F2_false_foreign_on_null_or_own',
                      'run=$run step=$step owner acct=$acct own orders=$ownOrdersBefore called foreign',
                    );
                  }
                }
              }

            case 3: // Delayed transactionUpdated (possibly double event!)
              final owner = rng.nextBool() ? 1 : 2;
              final legacy = rng.nextInt(4) == 0;
              final id = 'del-$run-${++orderSeq}';
              final order = (
                owner: owner,
                product: '$productPrefix.pro_monthly',
                token: legacy ? null : _tokenFor(owner, apple: isIos),
                legacy: legacy,
              );
              storeOrders[id] = order;
              currentVerifyFail = rng.nextBool();
              final payload = makePayload(id, order);
              unawaited(_sendTransactionUpdate(messenger, channelName, payload));
              if (rng.nextBool()) {
                // Double event!
                unawaited(_sendTransactionUpdate(messenger, channelName, payload));
              }
              await tester.pump();
              await drainPending();

            case 4: // Direct A -> B(null) -> A probe with delayed iOS order for A (Finding 3)
              if (isIos) {
                core.failFetch = false;
                c.accountUser = const AccountUserDto(id: 1);
                c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
                c.notifyListeners();
                await tester.pump();

                final beforeUpdates = startUpdatesCalls;
                core.failFetch = true;
                c.directSwitch(2, clearEntitlement: true);
                await tester.pump();

                final id = 'aba-$run-${++orderSeq}';
                final order = (
                  owner: 1,
                  product: 'apple.pro_monthly',
                  token: _tokenFor(1, apple: true),
                  legacy: false,
                );
                storeOrders[id] = order;
                unawaited(
                  _sendTransactionUpdate(
                    messenger,
                    channelName,
                    makePayload(id, order),
                  ),
                );
                await tester.pump();
                await drainPending();

                // Now switch directly back to A with entitlement loaded.
                core.failFetch = false;
                currentVerifyFail = false;
                c.accountUser = const AccountUserDto(id: 1);
                c.aiEntitlement = AiEntitlementState(_entitlementJson(1));
                c.notifyListeners();
                await tester.pump();
                await drainPending();

                if (startUpdatesCalls <= beforeUpdates || credited[id] != 1) {
                  record(
                    'F3_delayed_hidden_after_aba',
                    'run=$run step=$step startUpdates $beforeUpdates->$startUpdatesCalls credited=${credited[id]}',
                  );
                }
              }

            case 5: // Two concurrent restores by two accounts on a legacy order (Finding 4)
              final owner = rng.nextBool() ? 1 : 2;
              final other = owner == 1 ? 2 : 1;
              final id = 'leg-$run-${++orderSeq}';
              final order = (
                owner: owner,
                product: '$productPrefix.pro_monthly',
                token: null,
                legacy: true,
              );
              final otherOwnedBefore = storeOrders.values
                  .where((o) => o.owner == other)
                  .length;
              storeOrders[id] = order;
              final firstIsOther = rng.nextBool();
              final firstAcct = firstIsOther ? other : owner;
              final secondAcct = firstIsOther ? owner : other;

              core.failFetch = false;
              currentVerifyFail = false;
              c.accountUser = AccountUserDto(id: firstAcct);
              c.aiEntitlement = AiEntitlementState(_entitlementJson(firstAcct));
              c.notifyListeners();

              final gate = Completer<void>();
              final prevApple = core.onVerifyApple;
              final prevGoogle = core.onVerifyGoogle;
              Future<void> slowFirst(String oid, int? caller) async {
                if (oid == id && caller == firstAcct) {
                  await gate.future;
                }
                if (oid != id) {
                  await handleVerify(oid, caller);
                  return;
                }
                if (caller != owner) throw StateError('交易与当前账号不匹配');
                credited[id] = owner;
                verifiedConfirmed.add(id);
              }
              core.onVerifyApple = (jws, plan, acct) =>
                  slowFirst(jws.replaceFirst('jws-', ''), acct);
              core.onVerifyGoogle = (tok, prod, plan, acct) =>
                  slowFirst(tok, acct);

              allowSlow = false;
              final f1 = store.restorePurchasesDetailed().then<StoreRestoreReport?>(
                (r) => r,
                onError: (_) => null,
              );
              await tester.pump();

              c.accountUser = AccountUserDto(id: secondAcct);
              c.aiEntitlement = AiEntitlementState(_entitlementJson(secondAcct));
              c.notifyListeners();

              final f2 = store.restorePurchasesDetailed().then<StoreRestoreReport?>(
                (r) => r,
                onError: (_) => null,
              );
              await tester.pump();
              gate.complete();
              await drainPending();
              final r2 = await f2;
              final r1 = await f1;
              allowSlow = true;

              core.onVerifyApple = prevApple;
              core.onVerifyGoogle = prevGoogle;

              final ownerReport = firstIsOther ? r2 : r1;
              final otherReport = firstIsOther ? r1 : r2;
              if ((ownerReport != null &&
                      (credited[id] != owner || ownerReport.restored == 0)) ||
                  (otherReport != null &&
                      otherReport.restored > otherOwnedBefore)) {
                record(
                  'F4_legacy_verifying_collision',
                  'run=$run step=$step firstIsOther=$firstIsOther credited=${credited[id]} ownerRestored=${ownerReport?.restored} otherRestored=${otherReport?.restored} otherOwnedBefore=$otherOwnedBefore',
                );
              }

            case 6: // Drain slow fetches / verifies
              await drainPending();

            case 7: // Come online and refresh entitlement
              core.failFetch = false;
              currentVerifyFail = false;
              allowSlow = false;
              await c.refreshAiEntitlement();
              await drainPending();
              allowSlow = true;

            case 8: // Check foreign-token orders never marked under wrong account
              for (final e in storeOrders.entries) {
                if (!e.value.legacy) {
                  final wrongAcct = e.value.owner == 1 ? 2 : 1;
                  if (c
                      .unverifiedStoreOrdersFor(wrongAcct)
                      .any((o) => o.orderId == e.key)) {
                    record(
                      'wrong_account',
                      'run=$run step=$step tokenized order ${e.key} of ${e.value.owner} marked under $wrongAcct',
                    );
                  }
                }
              }

            case 9: // Never-answering or late-answering entitlement during runAiStoreRestore
              if (c.accountUser != null) {
                final acct = c.accountUser!.id;
                final flight = aiBillingFlightOf(c);
                final prevOnFetch = core.onFetchWait;
                final hungFetch = Completer<void>();
                c.directSwitch(acct, clearEntitlement: true);
                final unverifiedBefore = c
                    .unverifiedStoreOrdersFor(acct)
                    .map((o) => o.orderId)
                    .toSet();
                core.failFetch = false;
                core.onFetchWait = (_) => hungFetch.future;
                neverAnswerEvents++;

                unawaited(runAiStoreRestore(c));
                await tester.pump(const Duration(milliseconds: 80));
                await tester.pump();

                if (flight.restoreInFlight || flight.action != null) {
                  record(
                    'hung_flight',
                    'run=$run step=$step hung entitlement left restoreInFlight=${flight.restoreInFlight} action=${flight.action}',
                  );
                }
                if (c.aiEntitlementFor(acct) != null) {
                  record(
                    'unknown_corrupted',
                    'run=$run step=$step timed-out entitlement became non-null',
                  );
                }
                final unverifiedAfter = c
                    .unverifiedStoreOrdersFor(acct)
                    .map((o) => o.orderId)
                    .toSet();
                if (!unverifiedAfter.containsAll(unverifiedBefore)) {
                  record(
                    'unknown_corrupted',
                    'run=$run step=$step hung entitlement cleared unverified orders',
                  );
                }
                core.onFetchWait = prevOnFetch;

                // 50% late answer after timeout (optionally after switching away).
                if (rng.nextBool()) {
                  lateAnswerEvents++;
                  final switchedAway = rng.nextBool();
                  if (switchedAway) {
                    c.directSwitch(acct == 1 ? 2 : 1, clearEntitlement: true);
                  }
                  hungFetch.complete();
                  await tester.pump();
                  await drainPending();
                  if (switchedAway && c.aiEntitlementFor(acct == 1 ? 2 : 1) != null) {
                    record(
                      'wrong_account',
                      'run=$run step=$step late entitlement for $acct wrote into switched account',
                    );
                  }
                }
              }

            case 10: // Never-answering or late-answering store restorePurchases
              if (c.accountUser != null) {
                final acct = c.accountUser!.id;
                final flight = aiBillingFlightOf(c);
                core.failFetch = false;
                c.aiEntitlement = AiEntitlementState(_entitlementJson(acct));
                c.notifyListeners();

                final id = 'late-$run-${++orderSeq}';
                final order = (
                  owner: acct,
                  product: '$productPrefix.pro_monthly',
                  token: _tokenFor(acct, apple: isIos),
                  legacy: false,
                );
                storeOrders[id] = order;
                final gate = Completer<List<Map<String, dynamic>>>();
                nextRestoreGate = gate;
                neverAnswerEvents++;

                unawaited(runAiStoreRestore(c));
                await tester.pump(const Duration(milliseconds: 80));
                await tester.pump();

                if (flight.restoreInFlight || flight.action != null) {
                  record(
                    'hung_flight',
                    'run=$run step=$step hung store restore left restoreInFlight=${flight.restoreInFlight} action=${flight.action}',
                  );
                }

                if (rng.nextBool()) {
                  lateAnswerEvents++;
                  final switchMode = rng.nextInt(3); // 0=stay, 1=other, 2=null
                  if (switchMode == 1) {
                    c.directSwitch(acct == 1 ? 2 : 1, clearEntitlement: true);
                  } else if (switchMode == 2) {
                    c.directSwitch(null, clearEntitlement: true);
                  }
                  currentVerifyFail = rng.nextBool();
                  allowSlow = false;
                  gate.complete([
                    for (final e in storeOrders.entries)
                      makePayload(e.key, e.value),
                  ]);
                  await tester.pump();
                  await drainPending();
                  allowSlow = true;

                  final wasCredited = credited[id] == acct;
                  final wasMarked = c
                      .unverifiedStoreOrdersFor(acct)
                      .any((o) => o.orderId == id);
                  if (!wasCredited && !wasMarked) {
                    record(
                      'late_order_dropped',
                      'run=$run step=$step late restore order $id for acct=$acct neither credited nor marked (switchMode=$switchMode)',
                    );
                  }
                  final other = acct == 1 ? 2 : 1;
                  if (c
                      .unverifiedStoreOrdersFor(other)
                      .any((o) => o.orderId == id)) {
                    record(
                      'wrong_account',
                      'run=$run step=$step late restore order $id marked under $other',
                    );
                  }
                }
              }

            case 11: // Superseded refreshAiEntitlement while ensureAiEntitlementLoaded waits
              if (c.accountUser != null) {
                final acct = c.accountUser!.id;
                final prevOnFetch = core.onFetchWait;
                c.directSwitch(acct, clearEntitlement: true);
                core.failFetch = false;
                final g1 = Completer<void>();
                final g2 = Completer<void>();
                var calls = 0;
                core.onFetchWait = (_) {
                  calls++;
                  if (calls == 1) return g1.future;
                  if (calls == 2) return g2.future;
                  return Future<void>.value();
                };
                supersededEvents++;

                unawaited(c.refreshAiEntitlement());
                await tester.pump();
                var ensureSettled = false;
                unawaited(
                  c.ensureAiEntitlementLoaded().then((_) => ensureSettled = true),
                );
                await tester.pump();
                unawaited(c.refreshAiEntitlement());
                await tester.pump();

                if (rng.nextBool()) {
                  // Flight 1 returns early before Flight 2.
                  g1.complete();
                  await tester.pump();
                }
                // Flight 2 succeeds (while Flight 1 may still be hanging!).
                g2.complete();
                await tester.pump();
                await tester.pump();

                if (!ensureSettled || c.aiEntitlementFor(acct) == null) {
                  record(
                    'superseded_wait_failed',
                    'run=$run step=$step settled=$ensureSettled entLoaded=${c.aiEntitlementFor(acct) != null}',
                  );
                }
                core.onFetchWait = prevOnFetch;
              }
          }
        }

        await drainPending();
        if (activePurchase != null && !activePurchase!.isCompleted) {
          activePurchase!.complete({'status': 'cancelled'});
        }
        store.dispose();
        c.dispose();
        messenger.setMockMethodCallHandler(ch, null);
      }

      final totalViolations = violations.values.fold<int>(0, (a, b) => a + b);
      // ignore: avoid_print
      print(
        'WALK_SUMMARY runs=320 steps=$totalSteps neverAnswer=$neverAnswerEvents lateAnswer=$lateAnswerEvents superseded=$supersededEvents totalViolations=$totalViolations breakdown=$violations samples=$sampleViolations',
      );
      expect(
        totalViolations,
        0,
        reason: 'violations=$violations samples=$sampleViolations',
      );
    },
  );

  test('storePurchaseOutcome covers all 6 StorePurchaseStatus values with truthful copy', () {
    for (final status in StorePurchaseStatus.values) {
      final outcome = storePurchaseOutcome(1, StorePurchaseResult(status));
      if (status == StorePurchaseStatus.verified) {
        expect(outcome.message, '订阅已同步。');
        expect(outcome.isToast, isTrue);
      } else {
        expect(outcome.message, isNot('订阅已同步。'));
        expect(outcome.message, isNot(contains('订阅已同步')));
      }
    }
    final paidUnverified = storePurchaseOutcome(
      1,
      const StorePurchaseResult(StorePurchaseStatus.paidUnverified),
    );
    expect(paidUnverified.message, contains('已收到扣款'));
    expect(paidUnverified.message, contains('恢复购买'));

    final paidUnverifiedWithErr = storePurchaseOutcome(
      1,
      const StorePurchaseResult(
        StorePurchaseStatus.paidUnverified,
        message: 'network error',
      ),
    );
    expect(paidUnverifiedWithErr.message, contains('network error'));
    expect(paidUnverifiedWithErr.message, contains('已收到扣款'));
    expect(paidUnverifiedWithErr.message, contains('恢复购买'));

    final foreign = storePurchaseOutcome(
      1,
      const StorePurchaseResult(StorePurchaseStatus.foreignAccount),
    );
    expect(foreign.message, '该订单属于其他账号，请登录购买时的账号后恢复。');
    expect(
      storePurchaseOutcome(
        1,
        const StorePurchaseResult(StorePurchaseStatus.pending),
      ).message,
      '购买等待确认。',
    );
    expect(
      storePurchaseOutcome(
        1,
        const StorePurchaseResult(StorePurchaseStatus.cancelled),
      ).message,
      '购买已取消。',
    );
    expect(
      storePurchaseOutcome(
        1,
        const StorePurchaseResult(StorePurchaseStatus.error),
      ).message,
      '应用商店购买失败，请重试。',
    );
  });

  testWidgets(
    'round2 regression 1a: never-answering entitlement ends flight, keeps unknown unknown, and re-enables 恢复购买 for all accounts',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      var restoreNativeCalls = 0;
      final finished = <String>[];
      final storeOrders = <Map<String, dynamic>>[
        {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-hung-ent',
          'signedTransaction': 'jws-hung-ent',
          'accountToken': _tokenFor(1, apple: true),
        },
      ];
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return const [
              {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
            ];
          case 'restorePurchases':
            restoreNativeCalls++;
            return List<Map<String, dynamic>>.from(storeOrders);
          case 'finishTransaction':
            final id = (call.arguments as Map)['transactionId'] as String;
            finished.add(id);
            storeOrders.removeWhere((o) => o['transactionId'] == id);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
        loadEntitlement: false,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        credited[jws] = acct!;
      };
      // First entitlement fetch hangs forever.
      var hangFirstFetch = true;
      core.onFetchWait = (_) {
        if (hangFirstFetch) return Completer<void>().future;
        return Future<void>.value();
      };
      c.markUnverifiedStoreOrder(
        1,
        orderId: 'tx-hung-ent',
        productId: 'apple.pro_monthly',
      );

      await _pumpApp(tester, c);
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await _drainUi(tester);

      final dialogRestoreButtons = find.descendant(
        of: find.byType(DialogPane),
        matching: find.ancestor(
          of: find.text('恢复购买'),
          matching: find.byType(AppButton),
        ),
      );
      expect(dialogRestoreButtons, findsNWidgets(2));
      await tester.tap(dialogRestoreButtons.first);
      // Advance past both entitlement timeout (15s) and restore timeout (45s).
      await tester.pump(const Duration(seconds: 20));
      await tester.pump(const Duration(seconds: 30));
      await _drainUi(tester);

      // Unknown stayed unknown: store was not called, order still unverified, entitlement still null.
      expect(restoreNativeCalls, 0);
      expect(c.aiEntitlement, isNull);
      expect(
        c.unverifiedStoreOrdersFor(1).map((o) => o.orderId),
        ['tx-hung-ent'],
      );
      expect(find.textContaining('其他账号'), findsNothing);
      // Both 恢复购买 buttons (banner and dialog footer) must be enabled again!
      for (final btn in tester.widgetList<AppButton>(dialogRestoreButtons)) {
        expect(btn.onPress, isNotNull);
      }

      // Also enabled after switching to another account B.
      c.accountUser = const AccountUserDto(id: 2);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(2));
      c.notifyListeners();
      await _drainUi(tester);
      final footerRestoreB = find.descendant(
        of: find.byType(DialogPane),
        matching: find.ancestor(
          of: find.text('恢复购买'),
          matching: find.byType(AppButton),
        ),
      );
      expect(tester.widget<AppButton>(footerRestoreB.first).onPress, isNotNull);

      // Switch back to A (still null entitlement), network recovers -> next tap starts a fresh fetch and restores!
      c.directSwitch(1, clearEntitlement: true);
      hangFirstFetch = false;
      final fetchesBeforeRetry = core.fetchCalls;
      await _drainUi(tester);
      await tester.tap(dialogRestoreButtons.first);
      await _drainUi(tester, pumps: 12);

      expect(core.fetchCalls, greaterThan(fetchesBeforeRetry));
      expect(restoreNativeCalls, 1);
      expect(credited['jws-hung-ent'], 1);
      expect(finished, ['tx-hung-ent']);
      expect(c.hasUnverifiedStoreOrders, isFalse);

      // Direct service calls (restorePurchasesDetailed and purchase) also settle instead of hanging.
      c.directSwitch(1, clearEntitlement: true);
      hangFirstFetch = true;
      final store = c.billingService as StoreBillingService;
      Object? directRestoreErr;
      var directRestoreSettled = false;
      unawaited(
        store.restorePurchasesDetailed().then(
          (_) => directRestoreSettled = true,
          onError: (Object e) {
            directRestoreErr = e;
            directRestoreSettled = true;
          },
        ),
      );
      await tester.pump(const Duration(seconds: 20));
      await _drainUi(tester);
      expect(directRestoreSettled, isTrue);
      expect(directRestoreErr, isNotNull);

      StorePurchaseResult? directPurchaseResult;
      unawaited(
        store.purchase('apple.pro_monthly').then((r) => directPurchaseResult = r),
      );
      await tester.pump(const Duration(seconds: 20));
      await _drainUi(tester);
      expect(directPurchaseResult, isNotNull);
      expect(directPurchaseResult!.status, StorePurchaseStatus.error);

      await _closeDialogs(tester);
    },
  );

  testWidgets(
    'round2 regression 1b: never-answering store restore ends restoreInFlight without dropping orders; payment sheet has no timeout',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      var restoreNativeCalls = 0;
      final finished = <String>[];
      final storeOrders = <Map<String, dynamic>>[
        {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-hung-store',
          'signedTransaction': 'jws-hung-store',
          'accountToken': _tokenFor(1, apple: true),
        },
      ];
      Completer<Map<String, dynamic>>? purchaseSheet;
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return const [
              {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
            ];
          case 'restorePurchases':
            restoreNativeCalls++;
            if (restoreNativeCalls == 1) {
              // First restore call to the store never answers.
              return Completer<List<Map<String, dynamic>>>().future;
            }
            return List<Map<String, dynamic>>.from(storeOrders);
          case 'purchase':
            purchaseSheet = Completer<Map<String, dynamic>>();
            return purchaseSheet!.future;
          case 'finishTransaction':
            final id = (call.arguments as Map)['transactionId'] as String;
            finished.add(id);
            storeOrders.removeWhere((o) => o['transactionId'] == id);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        credited[jws] = acct!;
      };
      c.markUnverifiedStoreOrder(
        1,
        orderId: 'tx-hung-store',
        productId: 'apple.pro_monthly',
      );

      await _pumpApp(tester, c);
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await _drainUi(tester);

      final dialogRestoreButtons = find.descendant(
        of: find.byType(DialogPane),
        matching: find.ancestor(
          of: find.text('恢复购买'),
          matching: find.byType(AppButton),
        ),
      );
      await tester.tap(dialogRestoreButtons.first);
      await tester.pump(const Duration(seconds: 50));
      await _drainUi(tester);

      // restoreInFlight must end: both 恢复购买 buttons enabled, order still marked unverified.
      expect(restoreNativeCalls, 1);
      expect(
        c.unverifiedStoreOrdersFor(1).map((o) => o.orderId),
        ['tx-hung-store'],
      );
      for (final btn in tester.widgetList<AppButton>(dialogRestoreButtons)) {
        expect(btn.onPress, isNotNull);
      }

      // Second tap starts a new restore and succeeds.
      await tester.tap(dialogRestoreButtons.first);
      await _drainUi(tester, pumps: 12);
      expect(restoreNativeCalls, 2);
      expect(credited['jws-hung-store'], 1);
      expect(finished, ['tx-hung-store']);
      expect(c.hasUnverifiedStoreOrders, isFalse);

      // Payment sheet itself has NO timeout: waiting 10 minutes still completes cleanly.
      final store = c.billingService as StoreBillingService;
      StorePurchaseResult? longSheetResult;
      unawaited(
        store
            .purchase('apple.pro_monthly')
            .then((r) => longSheetResult = r),
      );
      await _drainUi(tester);
      expect(purchaseSheet, isNotNull);
      await tester.pump(const Duration(minutes: 10));
      expect(longSheetResult, isNull);
      purchaseSheet!.complete({
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-slow-user',
        'signedTransaction': 'jws-slow-user',
        'accountToken': _tokenFor(1, apple: true),
      });
      await _drainUi(tester, pumps: 12);
      expect(longSheetResult?.status, StorePurchaseStatus.verified);
      expect(credited['jws-slow-user'], 1);
      expect(finished, contains('tx-slow-user'));

      await _closeDialogs(tester);
    },
  );

  testWidgets(
    'round2 regression 1c: late store restore answer is still processed for the account it belongs to',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      var lateRestore = Completer<List<Map<String, dynamic>>>();
      final finished = <String>[];
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'loadProducts':
            return const [
              {'productId': 'apple.pro_monthly', 'price': '¥12.00'},
            ];
          case 'restorePurchases':
            return lateRestore.future;
          case 'finishTransaction':
            finished.add('${(call.arguments as Map)['transactionId']}');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        credited[jws] = acct!;
      };

      // (1) Same account A: restore times out (re-enabling 恢复购买), then store answers late -> verified & finished.
      c.markUnverifiedStoreOrder(
        1,
        orderId: 'tx-late-same',
        productId: 'apple.pro_monthly',
      );
      await _pumpApp(tester, c);
      final host = tester.element(find.byType(Scaffold).first);
      unawaited(showAiSubscriptionDialog(host, c));
      await _drainUi(tester);

      final restoreBtns = find.descendant(
        of: find.byType(DialogPane),
        matching: find.ancestor(
          of: find.text('恢复购买'),
          matching: find.byType(AppButton),
        ),
      );
      await tester.tap(restoreBtns.first);
      await tester.pump(const Duration(seconds: 50));
      await _drainUi(tester);
      expect(tester.widget<AppButton>(restoreBtns.first).onPress, isNotNull);
      expect(c.hasUnverifiedStoreOrders, isTrue);

      lateRestore.complete([
        {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-late-same',
          'signedTransaction': 'jws-late-same',
          'accountToken': _tokenFor(1, apple: true),
        },
      ]);
      await _drainUi(tester, pumps: 12);
      expect(credited['jws-late-same'], 1);
      expect(finished, ['tx-late-same']);
      expect(c.hasUnverifiedStoreOrders, isFalse);

      // (2) Account switched A -> B after timeout, before late store answer arrives:
      //     A's order is marked unverified for A (never dropped, never credited to B, never finished).
      lateRestore = Completer<List<Map<String, dynamic>>>();
      final store = c.billingService as StoreBillingService;
      Object? timeoutErr;
      unawaited(
        store.restorePurchasesDetailed().then(
          (_) {},
          onError: (Object e) => timeoutErr = e,
        ),
      );
      await tester.pump(const Duration(seconds: 50));
      await _drainUi(tester);
      expect(timeoutErr, isNotNull);

      c.accountUser = const AccountUserDto(id: 2);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(2));
      c.notifyListeners();
      await _drainUi(tester);

      lateRestore.complete([
        {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-late-switched-A',
          'signedTransaction': 'jws-late-switched-A',
          'accountToken': _tokenFor(1, apple: true),
        },
      ]);
      await _drainUi(tester, pumps: 12);
      expect(
        c.unverifiedStoreOrdersFor(1).map((o) => o.orderId),
        contains('tx-late-switched-A'),
      );
      expect(c.unverifiedStoreOrdersFor(2), isEmpty);
      expect(credited.containsKey('jws-late-switched-A'), isFalse);
      expect(finished, isNot(contains('tx-late-switched-A')));

      await _closeDialogs(tester);
    },
  );

  testWidgets(
    'round2 regression 2 (finding 3): ensureAiEntitlementLoaded waits for newest refresh of same account when superseded',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      final finished = <String>[];
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'restorePurchases':
            return [
              {
                'status': 'purchased',
                'productId': 'apple.pro_monthly',
                'transactionId': 'tx-superseded',
                'signedTransaction': 'jws-superseded',
                'accountToken': _tokenFor(1, apple: true),
              },
            ];
          case 'finishTransaction':
            finished.add('${(call.arguments as Map)['transactionId']}');
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
        loadEntitlement: false,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      final credited = <String, int>{};
      core.onVerifyApple = (jws, plan, acct) async {
        credited[jws] = acct!;
      };

      final fetchGates = <Completer<void>>[];
      var gatedFetches = 2;
      core.onFetchWait = (_) {
        if (fetchGates.length < gatedFetches) {
          final gate = Completer<void>();
          fetchGates.add(gate);
          return gate.future;
        }
        return Future<void>.value();
      };

      // (a) Flight 1 starts -> restore joins Flight 1 -> Flight 2 supersedes Flight 1 -> Flight 1 finishes BEFORE Flight 2 -> Flight 2 succeeds.
      unawaited(c.refreshAiEntitlement());
      await tester.pump();
      expect(fetchGates.length, 1);

      final store = c.billingService as StoreBillingService;
      final restoreFuture = store.restorePurchasesDetailed();
      await tester.pump();

      unawaited(c.refreshAiEntitlement());
      await tester.pump();
      expect(fetchGates.length, 2);

      // Flight 1 returns first (superseded); Flight 2 returns second (succeeds).
      fetchGates[0].complete();
      await tester.pump();
      fetchGates[1].complete();
      final report = await restoreFuture;

      expect(report.restored, 1);
      expect(credited['jws-superseded'], 1);
      expect(finished, ['tx-superseded']);

      // (b) Flight 1 hangs forever -> ensureAiEntitlementLoaded joins it -> Flight 2 starts and succeeds -> resolves immediately without waiting for timeout.
      c.directSwitch(1, clearEntitlement: true);
      fetchGates.clear();
      gatedFetches = 2;
      unawaited(c.refreshAiEntitlement());
      await tester.pump();
      expect(fetchGates.length, 1);

      var ensureDone = false;
      unawaited(c.ensureAiEntitlementLoaded().then((_) => ensureDone = true));
      await tester.pump();

      unawaited(c.refreshAiEntitlement());
      await tester.pump();
      expect(fetchGates.length, 2);
      fetchGates[1].complete();
      await tester.pump();
      await tester.pump();

      expect(ensureDone, isTrue);
      expect(c.aiEntitlementFor(1), isNotNull);
    },
  );

  testWidgets(
    'round3 regression F1a: late Restore 1 finishing order before Restore 2 never double-verifies, fails ack, or emits contradictory messages',
    (tester) async {
      final prevTimeout = aiBillingPurchaseTimeout;
      final prevRestoreTimeout = storeBillingRestoreTimeout;
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      storeBillingRestoreTimeout = const Duration(milliseconds: 50);
      addTearDown(() {
        aiBillingPurchaseTimeout = prevTimeout;
        storeBillingRestoreTimeout = prevRestoreTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const google = MethodChannel('keytao/billing/google');
      final consumed = <String>{};
      var ackCalls = 0;
      final restoreGates = <Completer<List<Map<String, dynamic>>>>[];
      messenger.setMockMethodCallHandler(google, (call) async {
        switch (call.method) {
          case 'restorePurchases':
            final g = Completer<List<Map<String, dynamic>>>();
            restoreGates.add(g);
            return g.future;
          case 'acknowledgePurchase':
            ackCalls++;
            final tok = (call.arguments as Map)['purchaseToken'] as String;
            if (consumed.contains(tok)) {
              throw PlatformException(
                code: 'play_billing',
                message: 'Unknown Google Play purchase',
              );
            }
            consumed.add(tok);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(google, null));

      for (final restore2ReturnsSnapshot in [true, false]) {
        consumed.clear();
        ackCalls = 0;
        restoreGates.clear();
        var verifyGoogleCount = 0;

        final c = _OwnerTestController(
          channel: BillingChannel.googlePlay,
          platform: BridgePlatform.android,
          initialAccount: 1,
        );
        core.currentAccountId = () => c.accountUser?.id ?? 0;
        core.onVerifyGoogle = (tok, prod, plan, acct) async {
          verifyGoogleCount++;
        };

        final messages = <String>[];
        final flight = aiBillingFlightOf(c);
        flight.onDialogOutcome = (AiBillingOutcome o) {
          messages.add(o.message);
          return true;
        };

        final order = {
          'status': 'purchased',
          'productId': 'google.pro_monthly',
          'purchaseToken': 'ptok-race-1',
          'accountToken': _tokenFor(1, apple: false),
        };

        // Restore 1 starts and times out.
        unawaited(runAiStoreRestore(c));
        await tester.pump();
        expect(restoreGates.length, 1);
        await tester.pump(const Duration(milliseconds: 80));
        await tester.pump();
        expect(flight.restoreInFlight, isFalse);

        // Restore 2 starts while Restore 1 is still in flight.
        messages.clear();
        unawaited(runAiStoreRestore(c));
        await tester.pump();
        expect(restoreGates.length, 2);

        // Restore 1 returns late FIRST and verifies/consumes ptok-race-1.
        restoreGates[0].complete([order]);
        await tester.pump();
        await tester.pump();

        // Restore 2 then returns either the same snapshot or [].
        restoreGates[1].complete(restore2ReturnsSnapshot ? [order] : const []);
        await tester.pump();
        await tester.pump();

        expect(
          verifyGoogleCount,
          1,
          reason: 'snapshot=$restore2ReturnsSnapshot messages=$messages',
        );
        expect(
          ackCalls,
          1,
          reason: 'snapshot=$restore2ReturnsSnapshot messages=$messages',
        );
        expect(
          c.hasUnverifiedStoreOrders,
          isFalse,
          reason: 'snapshot=$restore2ReturnsSnapshot',
        );
        expect(
          messages,
          ['购买已恢复。'],
          reason: 'snapshot=$restore2ReturnsSnapshot got $messages',
        );

        c.billingService.dispose();
        c.dispose();
      }
    },
  );

  testWidgets(
    'round3 regression F1b: slow entitlement load + overlapping restore never double-verifies or emits contradictory messages',
    (tester) async {
      final prevTimeout = aiBillingPurchaseTimeout;
      final prevRestoreTimeout = storeBillingRestoreTimeout;
      final prevEntTimeout = aiEntitlementFetchTimeout;
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      storeBillingRestoreTimeout = const Duration(milliseconds: 50);
      aiEntitlementFetchTimeout = const Duration(milliseconds: 30);
      addTearDown(() {
        aiBillingPurchaseTimeout = prevTimeout;
        storeBillingRestoreTimeout = prevRestoreTimeout;
        aiEntitlementFetchTimeout = prevEntTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const google = MethodChannel('keytao/billing/google');
      final consumed = <String>{};
      var ackCalls = 0;
      final restoreGates = <Completer<List<Map<String, dynamic>>>>[];
      messenger.setMockMethodCallHandler(google, (call) async {
        switch (call.method) {
          case 'restorePurchases':
            final g = Completer<List<Map<String, dynamic>>>();
            restoreGates.add(g);
            return g.future;
          case 'acknowledgePurchase':
            ackCalls++;
            final tok = (call.arguments as Map)['purchaseToken'] as String;
            if (consumed.contains(tok)) {
              throw PlatformException(
                code: 'play_billing',
                message: 'Unknown Google Play purchase',
              );
            }
            consumed.add(tok);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(google, null));

      final c = _OwnerTestController(
        channel: BillingChannel.googlePlay,
        platform: BridgePlatform.android,
        initialAccount: 1,
        loadEntitlement: false,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      var verifyGoogleCount = 0;
      core.onVerifyGoogle = (tok, prod, plan, acct) async {
        verifyGoogleCount++;
      };
      var firstFetch = true;
      core.onFetchWait = (_) async {
        if (firstFetch) {
          firstFetch = false;
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
      };

      final messages = <String>[];
      final flight = aiBillingFlightOf(c);
      flight.onDialogOutcome = (AiBillingOutcome o) {
        messages.add(o.message);
        return true;
      };

      final order = {
        'status': 'purchased',
        'productId': 'google.pro_monthly',
        'purchaseToken': 'ptok-timer-race',
        'accountToken': _tokenFor(1, apple: false),
      };

      // Restore 1: entitlement takes 15ms, then store call starts.
      unawaited(runAiStoreRestore(c));
      await tester.pump(const Duration(milliseconds: 16));
      expect(restoreGates.length, 1);

      // With no second timer, at 54ms (38ms into 50ms store call) Restore 1 is still waiting;
      // once the single 50ms store timer fires (at ~66ms), the button unlocks cleanly.
      await tester.pump(const Duration(milliseconds: 38));
      await tester.pump();
      if (flight.restoreInFlight) {
        await tester.pump(const Duration(milliseconds: 20));
        await tester.pump();
      }
      expect(flight.restoreInFlight, isFalse);

      // Restore 2 starts and succeeds immediately.
      messages.clear();
      unawaited(runAiStoreRestore(c));
      await tester.pump();
      expect(restoreGates.length, 2);
      restoreGates[1].complete([order]);
      await tester.pump();
      await tester.pump();
      expect(verifyGoogleCount, 1);
      expect(ackCalls, 1);
      expect(messages, ['购买已恢复。']);

      // Restore 1 returns late with [order] -> must NOT double verify, fail ack, or speak!
      restoreGates[0].complete([order]);
      await tester.pump();
      await tester.pump();

      expect(verifyGoogleCount, 1);
      expect(ackCalls, 1);
      expect(c.hasUnverifiedStoreOrders, isFalse);
      expect(messages, ['购买已恢复。']);
    },
  );

  testWidgets(
    'round3 regression F2a: hung server verify frees button after step limit, retries on next restore, and late yes advances order',
    (tester) async {
      final prevTimeout = aiBillingPurchaseTimeout;
      final prevRestoreTimeout = storeBillingRestoreTimeout;
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      storeBillingRestoreTimeout = const Duration(milliseconds: 50);
      addTearDown(() {
        aiBillingPurchaseTimeout = prevTimeout;
        storeBillingRestoreTimeout = prevRestoreTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      final finished = <String>[];
      final storeOrders = <Map<String, dynamic>>[
        {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-hang-verify',
          'signedTransaction': 'jws-hang-verify',
          'accountToken': _tokenFor(1, apple: true),
        },
      ];
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'restorePurchases':
            return List<Map<String, dynamic>>.from(storeOrders);
          case 'finishTransaction':
            final id = (call.arguments as Map)['transactionId'] as String;
            finished.add(id);
            storeOrders.removeWhere((o) => o['transactionId'] == id);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;

      var attempts = 0;
      final firstVerifyGate = Completer<void>();
      core.onVerifyApple = (jws, plan, acct) async {
        attempts++;
        if (attempts == 1) {
          await firstVerifyGate.future;
        }
      };

      final flight = aiBillingFlightOf(c);
      unawaited(runAiStoreRestore(c));
      await tester.pump();
      expect(attempts, 1);

      // After step limit: button is free, order stays open/visible.
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(flight.restoreInFlight, isFalse);
      expect(flight.action, isNull);
      expect(c.hasUnverifiedStoreOrders, isTrue);
      expect(finished, isEmpty);

      // Next restore retries verify (attempt 2) and completes!
      unawaited(runAiStoreRestore(c));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(attempts, 2);
      expect(finished, ['tx-hang-verify']);
      expect(c.hasUnverifiedStoreOrders, isFalse);

      // Even if hung attempt 1 resolves late now, finished order is untouched.
      firstVerifyGate.complete();
      await tester.pump();
      expect(finished, ['tx-hang-verify']);
      expect(c.hasUnverifiedStoreOrders, isFalse);

      // Part 2: late yes after timeout (without retry) also moves order forward to finished!
      attempts = 0;
      finished.clear();
      final lateYesGate = Completer<void>();
      storeOrders.add({
        'status': 'purchased',
        'productId': 'apple.pro_monthly',
        'transactionId': 'tx-late-yes',
        'signedTransaction': 'jws-late-yes',
        'accountToken': _tokenFor(1, apple: true),
      });
      core.onVerifyApple = (jws, plan, acct) async {
        attempts++;
        await lateYesGate.future;
      };
      unawaited(runAiStoreRestore(c));
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(flight.restoreInFlight, isFalse);
      expect(c.hasUnverifiedStoreOrders, isTrue);

      lateYesGate.complete();
      await tester.pump();
      await tester.pump();
      expect(finished, ['tx-late-yes']);
      expect(c.hasUnverifiedStoreOrders, isFalse);
    },
  );

  testWidgets(
    'round3 regression F2b: hung store finalize frees button, never double-verifies server, and retries finalize on next restore',
    (tester) async {
      final prevTimeout = aiBillingPurchaseTimeout;
      final prevRestoreTimeout = storeBillingRestoreTimeout;
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      storeBillingRestoreTimeout = const Duration(milliseconds: 50);
      addTearDown(() {
        aiBillingPurchaseTimeout = prevTimeout;
        storeBillingRestoreTimeout = prevRestoreTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const google = MethodChannel('keytao/billing/google');
      var ackCalls = 0;
      final firstAckGate = Completer<void>();
      final storeOrders = <Map<String, dynamic>>[
        {
          'status': 'purchased',
          'productId': 'google.pro_monthly',
          'purchaseToken': 'ptok-hang-ack',
          'accountToken': _tokenFor(1, apple: false),
        },
      ];
      messenger.setMockMethodCallHandler(google, (call) async {
        switch (call.method) {
          case 'restorePurchases':
            return List<Map<String, dynamic>>.from(storeOrders);
          case 'acknowledgePurchase':
            ackCalls++;
            if (ackCalls == 1) {
              await firstAckGate.future;
            }
            final tok = (call.arguments as Map)['purchaseToken'] as String;
            storeOrders.removeWhere((o) => o['purchaseToken'] == tok);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(google, null));

      final c = _OwnerTestController(
        channel: BillingChannel.googlePlay,
        platform: BridgePlatform.android,
        initialAccount: 1,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;

      var verifyCalls = 0;
      core.onVerifyGoogle = (tok, prod, plan, acct) async {
        verifyCalls++;
      };

      final flight = aiBillingFlightOf(c);
      unawaited(runAiStoreRestore(c));
      await tester.pump();
      expect(verifyCalls, 1);
      expect(ackCalls, 1);

      // Step timeout frees button while order stays verified (not finished).
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(flight.restoreInFlight, isFalse);
      expect(flight.action, isNull);

      // Retry: MUST NOT call server verify a 2nd time; MUST retry acknowledgePurchase!
      unawaited(runAiStoreRestore(c));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(verifyCalls, 1);
      expect(ackCalls, 2);
      expect(c.hasUnverifiedStoreOrders, isFalse);

      firstAckGate.complete();
      await tester.pump();
    },
  );

  testWidgets(
    'round3 regression F2c: no order waits for another when o1 hangs and o2 succeeds',
    (tester) async {
      final prevTimeout = aiBillingPurchaseTimeout;
      final prevRestoreTimeout = storeBillingRestoreTimeout;
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      storeBillingRestoreTimeout = const Duration(milliseconds: 50);
      addTearDown(() {
        aiBillingPurchaseTimeout = prevTimeout;
        storeBillingRestoreTimeout = prevRestoreTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      const apple = MethodChannel('keytao/billing/apple');
      final finished = <String>[];
      final storeOrders = <Map<String, dynamic>>[
        {
          'status': 'purchased',
          'productId': 'apple.lite_monthly',
          'transactionId': 'tx-o1-hung',
          'signedTransaction': 'jws-o1-hung',
          'accountToken': _tokenFor(1, apple: true),
        },
        {
          'status': 'purchased',
          'productId': 'apple.pro_monthly',
          'transactionId': 'tx-o2-fast',
          'signedTransaction': 'jws-o2-fast',
          'accountToken': _tokenFor(1, apple: true),
        },
      ];
      messenger.setMockMethodCallHandler(apple, (call) async {
        switch (call.method) {
          case 'restorePurchases':
            return List<Map<String, dynamic>>.from(storeOrders);
          case 'finishTransaction':
            final id = (call.arguments as Map)['transactionId'] as String;
            finished.add(id);
            storeOrders.removeWhere((o) => o['transactionId'] == id);
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(apple, null));

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;

      var o1Attempts = 0;
      core.onVerifyApple = (jws, plan, acct) async {
        if (jws == 'jws-o1-hung') {
          o1Attempts++;
          if (o1Attempts == 1) {
            return Completer<void>().future;
          }
        }
      };

      final flight = aiBillingFlightOf(c);
      unawaited(runAiStoreRestore(c));
      await tester.pump();
      await tester.pump();

      // o2 MUST finish immediately without waiting for o1's timeout!
      expect(finished, ['tx-o2-fast']);

      // After o1's step limit: button unlocks, o1 remains open/visible.
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(flight.restoreInFlight, isFalse);
      expect(c.unverifiedStoreOrdersFor(1).map((o) => o.orderId), ['tx-o1-hung']);

      // Next restore completes o1!
      unawaited(runAiStoreRestore(c));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(finished, ['tx-o2-fast', 'tx-o1-hung']);
      expect(c.hasUnverifiedStoreOrders, isFalse);
    },
  );

  testWidgets(
    'round3 regression F4: never-answering claimAiTrial frees buttons after timeout across accounts',
    (tester) async {
      final prevEntTimeout = aiEntitlementFetchTimeout;
      final prevPurchaseTimeout = aiBillingPurchaseTimeout;
      aiEntitlementFetchTimeout = const Duration(milliseconds: 50);
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      addTearDown(() {
        aiEntitlementFetchTimeout = prevEntTimeout;
        aiBillingPurchaseTimeout = prevPurchaseTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;
      core.onClaimTrial = (_) => Completer<String>().future;

      final flight = aiBillingFlightOf(c);
      unawaited(runAiTrialClaim(c));
      await tester.pump();
      expect(c.claimingAiTrial, isTrue);
      expect(flight.action, isNotNull);

      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(c.claimingAiTrial, isFalse);
      expect(flight.action, isNull);

      // Switching to Account 2 also leaves buttons free even if trial hung.
      core.onClaimTrial = (_) => Completer<String>().future;
      unawaited(runAiTrialClaim(c));
      await tester.pump();
      c.directSwitch(2, clearEntitlement: false);
      c.aiEntitlement = AiEntitlementState(_entitlementJson(2));
      c.notifyListeners();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pump();
      expect(c.claimingAiTrial, isFalse);
      expect(flight.action, isNull);
    },
  );

  testWidgets(
    'round3 regression C4: 10 minutes without entitlement answer issues 1 fetch and late answer never overwrites newer',
    (tester) async {
      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final c = _OwnerTestController(
        channel: BillingChannel.appStore,
        platform: BridgePlatform.ios,
        initialAccount: 1,
        loadEntitlement: false,
      );
      addTearDown(() {
        c.billingService.dispose();
        c.dispose();
      });
      core.currentAccountId = () => c.accountUser?.id ?? 0;

      final gate1 = Completer<void>();
      core.onFetchWait = (_) => gate1.future;

      await _pumpApp(tester, c);
      unawaited(c.refreshAiEntitlement());
      await tester.pump();
      expect(core.fetchCalls, 1);

      // Advance 10 full minutes: must NOT retry in a loop; still exactly 1 fetch.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(minutes: 1));
      }
      expect(core.fetchCalls, 1);
      expect(c.aiEntitlement, isNull);

      // Newer refresh succeeds; late gate1 completing afterward must NOT overwrite.
      core.onFetchWait = null;
      await c.refreshAiEntitlement();
      expect(c.aiEntitlementFor(1), isNotNull);
      final newer = c.aiEntitlementFor(1);
      gate1.complete();
      await tester.pump();
      expect(identical(c.aiEntitlementFor(1), newer), isTrue);
    },
  );

  testWidgets(
    'round3 invariant walk: 360 runs (180 iOS + 180 Play, 7200 steps) covering overlapping restores, hung verify/finalize, parallel orders, trial hang, restarts',
    (tester) async {
      final prevTimeout = aiBillingPurchaseTimeout;
      final prevEntTimeout = aiEntitlementFetchTimeout;
      final prevRestoreTimeout = storeBillingRestoreTimeout;
      aiBillingPurchaseTimeout = const Duration(milliseconds: 50);
      aiEntitlementFetchTimeout = const Duration(milliseconds: 30);
      storeBillingRestoreTimeout = const Duration(milliseconds: 50);
      addTearDown(() {
        aiBillingPurchaseTimeout = prevTimeout;
        aiEntitlementFetchTimeout = prevEntTimeout;
        storeBillingRestoreTimeout = prevRestoreTimeout;
      });

      final core = _BillingMockCore();
      RustLib.initMock(api: core);
      addTearDown(RustLib.dispose);

      final messenger = tester.binding.defaultBinaryMessenger;
      final violations = <String, int>{
        'lost_or_trapped_paid_order': 0,
        'double_credit': 0,
        'wrong_account': 0,
        'finish_before_verify': 0,
        'contradictory_restore_message': 0,
        'stuck_button': 0,
        'stale_entitlement_overwrite': 0,
      };
      final samples = <String>[];

      void record(String kind, String detail) {
        violations[kind] = (violations[kind] ?? 0) + 1;
        if (samples.length < 15) {
          samples.add('[$kind] $detail');
        }
      }

      var totalSteps = 0;
      var totalPaidOrders = 0;
      var totalOverlaps = 0;
      var totalRestarts = 0;

      for (var run = 0; run < 360; run++) {
        final isIos = run < 180;
        final rng = Random(20261228 + run * 131);
        final channelName =
            isIos ? 'keytao/billing/apple' : 'keytao/billing/google';
        final billingChannel =
            isIos ? BillingChannel.appStore : BillingChannel.googlePlay;
        final platform = isIos ? BridgePlatform.ios : BridgePlatform.android;
        final productPrefix = isIos ? 'apple' : 'google';
        final idKey = isIos ? 'transactionId' : 'purchaseToken';
        final finishMethod =
            isIos ? 'finishTransaction' : 'acknowledgePurchase';

        final storeOrders =
            <String, ({int owner, String product, String? token})>{};
        final credited = <String, int>{};
        final verifiedConfirmed = <String>{};
        final finished = <String>{};
        var orderSeq = 0;
        var recoveryMode = false;

        final openRestoreGates = <Completer<List<Map<String, dynamic>>>>[];
        final openVerifyGates = <Completer<void>>[];
        final openFinishGates = <Completer<void>>[];
        final openClaimGates = <Completer<String>>[];

        var c = _OwnerTestController(
          channel: billingChannel,
          platform: platform,
          initialAccount: 1,
        );
        final messages = <String>[];

        void bindFlight() {
          final flight = aiBillingFlightOf(c);
          flight.onDialogOutcome = (AiBillingOutcome o) {
            messages.add(o.message);
            return true;
          };
        }

        bindFlight();
        core.currentAccountId = () => c.accountUser?.id ?? 0;
        core.failFetch = false;
        core.onFetchWait = null;

        core.onClaimTrial = (_) {
          if (!recoveryMode && rng.nextInt(3) == 0) {
            final g = Completer<String>();
            openClaimGates.add(g);
            return g.future;
          }
          return Future<String>.value('{}');
        };

        Future<void> handleVerify(String orderId, int? callerAcct) async {
          final startedAtRestart = totalRestarts;
          final wasConfirmedBeforeCall = verifiedConfirmed.contains(orderId);
          if (!recoveryMode && rng.nextInt(4) == 0) {
            final g = Completer<void>();
            openVerifyGates.add(g);
            await g.future;
          }
          final order = storeOrders[orderId];
          final expectedOwner = order?.owner ?? credited[orderId];
          if (expectedOwner == null) {
            throw StateError('order missing');
          }
          if (callerAcct != expectedOwner) {
            throw StateError('交易与当前账号不匹配');
          }
          if (!recoveryMode && rng.nextInt(5) == 0) {
            throw StateError('verify transient error');
          }
          if (wasConfirmedBeforeCall && startedAtRestart == totalRestarts) {
            record(
              'double_credit',
              'run=$run order=$orderId owner=$expectedOwner re-verified after already confirmed to client',
            );
          }
          if (credited.containsKey(orderId) && credited[orderId] != expectedOwner) {
            record(
              'wrong_account',
              'run=$run order=$orderId credited to ${credited[orderId]} vs $expectedOwner',
            );
          }
          credited[orderId] = expectedOwner;
          if (startedAtRestart == totalRestarts) {
            verifiedConfirmed.add(orderId);
          }
        }

        core.onVerifyApple = (jws, plan, acct) =>
            handleVerify(jws.replaceFirst('jws-', ''), acct);
        core.onVerifyGoogle = (tok, prod, plan, acct) =>
            handleVerify(tok, acct);

        Map<String, dynamic> payloadFor(
          String id,
          ({int owner, String product, String? token}) o,
        ) => {
          'status': 'purchased',
          'productId': o.product,
          idKey: id,
          if (isIos) 'signedTransaction': 'jws-$id',
          if (o.token != null) 'accountToken': o.token,
        };

        final ch = MethodChannel(channelName);
        messenger.setMockMethodCallHandler(ch, (call) async {
          switch (call.method) {
            case 'startUpdates':
              return null;
            case 'restorePurchases':
              if (!recoveryMode && rng.nextInt(3) == 0) {
                final g = Completer<List<Map<String, dynamic>>>();
                openRestoreGates.add(g);
                return g.future;
              }
              return [
                for (final e in storeOrders.entries) payloadFor(e.key, e.value),
              ];
            case 'finishTransaction':
            case 'acknowledgePurchase':
              if (call.method != finishMethod) return null;
              final id = (call.arguments as Map)[idKey] as String;
              if (!recoveryMode && rng.nextInt(5) == 0) {
                final g = Completer<void>();
                openFinishGates.add(g);
                await g.future;
              }
              if (!credited.containsKey(id)) {
                record(
                  'finish_before_verify',
                  'run=$run finished $id before credit',
                );
              }
              if (!isIos && finished.contains(id)) {
                throw PlatformException(
                  code: 'play_billing',
                  message: 'Unknown Google Play purchase',
                );
              }
              finished.add(id);
              storeOrders.remove(id);
              return null;
            default:
              return null;
          }
        });

        for (var step = 0; step < 20; step++) {
          totalSteps++;
          final op = rng.nextInt(8);
          switch (op) {
            case 0: // Add 1-2 paid orders to store
              final count = rng.nextBool() ? 1 : 2;
              for (var k = 0; k < count; k++) {
                final owner = rng.nextBool() ? 1 : 2;
                final legacy = rng.nextInt(5) == 0;
                final id = 'r$run-o${++orderSeq}';
                storeOrders[id] = (
                  owner: owner,
                  product: '$productPrefix.pro_monthly',
                  token: legacy ? null : _tokenFor(owner, apple: isIos),
                );
                totalPaidOrders++;
              }

            case 1: // Tap restore (possibly overlapping with an already-timed-out restore!)
              if (c.accountUser != null) {
                final hadOpen = openRestoreGates.isNotEmpty;
                if (hadOpen) totalOverlaps++;
                messages.clear();
                unawaited(runAiStoreRestore(c));
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 70));
                await tester.pump();

                final flight = aiBillingFlightOf(c);
                if (flight.restoreInFlight || flight.action == AiBillingAction.restore) {
                  record(
                    'stuck_button',
                    'run=$run step=$step restore button stuck after limit',
                  );
                }
              }

            case 2: // Complete an open late restore gate (possibly while another restore runs!)
              if (openRestoreGates.isNotEmpty) {
                final gate = openRestoreGates.removeAt(0);
                final snapshot = [
                  for (final e in storeOrders.entries)
                    payloadFor(e.key, e.value),
                ];
                if (!gate.isCompleted) gate.complete(snapshot);
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 70));
                await tester.pump();
              }

            case 3: // Overlapping double restore race probe (Restore 1 hangs -> timeout -> Restore 2 starts -> both resolve in random order)
              if (c.accountUser != null && storeOrders.isNotEmpty) {
                totalOverlaps++;
                final acct = c.accountUser!.id;
                final ownBefore = storeOrders.entries
                    .where((e) => e.value.owner == acct)
                    .map((e) => e.key)
                    .toSet();
                if (ownBefore.isNotEmpty) {
                  final prevFail = core.failFetch;
                  core.failFetch = false;
                  c.aiEntitlement = AiEntitlementState(_entitlementJson(acct));
                  c.notifyListeners();

                  final g1 = Completer<List<Map<String, dynamic>>>();
                  final g2 = Completer<List<Map<String, dynamic>>>();
                  final savedHandler = messenger;
                  var callNo = 0;
                  final snap = [
                    for (final e in storeOrders.entries)
                      payloadFor(e.key, e.value),
                  ];
                  // Run restore 1 using queued restoreGates via handler override
                  savedHandler.setMockMethodCallHandler(ch, (call) async {
                    switch (call.method) {
                      case 'restorePurchases':
                        callNo++;
                        if (callNo == 1) return g1.future;
                        if (callNo == 2) return g2.future;
                        return [
                          for (final e in storeOrders.entries)
                            payloadFor(e.key, e.value),
                        ];
                      case 'finishTransaction':
                      case 'acknowledgePurchase':
                        if (call.method != finishMethod) return null;
                        final id = (call.arguments as Map)[idKey] as String;
                        if (!credited.containsKey(id)) {
                          record(
                            'finish_before_verify',
                            'run=$run finished $id before credit',
                          );
                        }
                        if (!isIos && finished.contains(id)) {
                          throw PlatformException(
                            code: 'play_billing',
                            message: 'Unknown Google Play purchase',
                          );
                        }
                        finished.add(id);
                        storeOrders.remove(id);
                        return null;
                      default:
                        return null;
                    }
                  });
                  recoveryMode = true;
                  unawaited(runAiStoreRestore(c));
                  await tester.pump();
                  await tester.pump(const Duration(milliseconds: 70));
                  await tester.pump();

                  messages.clear();
                  unawaited(runAiStoreRestore(c));
                  await tester.pump();

                  if (rng.nextBool()) {
                    g1.complete(snap);
                    await tester.pump();
                    await tester.pump();
                    g2.complete(rng.nextBool() ? snap : const []);
                  } else {
                    g2.complete(snap);
                    await tester.pump();
                    await tester.pump();
                    g1.complete(rng.nextBool() ? snap : const []);
                  }
                  await tester.pump();
                  await tester.pump(const Duration(milliseconds: 70));
                  await tester.pump();

                  final hasSuccess = messages.contains('购买已恢复。');
                  final hasContradiction = messages.any(
                    (m) => m.contains('验证失败') || m == '没有可恢复的购买。',
                  );
                  if (hasSuccess && hasContradiction) {
                    record(
                      'contradictory_restore_message',
                      'run=$run step=$step messages=$messages',
                    );
                  }
                  if (messages.length > 1) {
                    record(
                      'contradictory_restore_message',
                      'run=$run step=$step multiple messages for one restore: $messages',
                    );
                  }
                  recoveryMode = false;
                  core.failFetch = prevFail;

                  // Reinstall standard mock handler
                  messenger.setMockMethodCallHandler(ch, (call) async {
                    switch (call.method) {
                      case 'startUpdates':
                        return null;
                      case 'restorePurchases':
                        if (!recoveryMode && rng.nextInt(3) == 0) {
                          final g = Completer<List<Map<String, dynamic>>>();
                          openRestoreGates.add(g);
                          return g.future;
                        }
                        return [
                          for (final e in storeOrders.entries)
                            payloadFor(e.key, e.value),
                        ];
                      case 'finishTransaction':
                      case 'acknowledgePurchase':
                        if (call.method != finishMethod) return null;
                        final id = (call.arguments as Map)[idKey] as String;
                        if (!recoveryMode && rng.nextInt(5) == 0) {
                          final g = Completer<void>();
                          openFinishGates.add(g);
                          await g.future;
                        }
                        if (!credited.containsKey(id)) {
                          record(
                            'finish_before_verify',
                            'run=$run finished $id before credit',
                          );
                        }
                        if (!isIos && finished.contains(id)) {
                          throw PlatformException(
                            code: 'play_billing',
                            message: 'Unknown Google Play purchase',
                          );
                        }
                        finished.add(id);
                        storeOrders.remove(id);
                        return null;
                      default:
                        return null;
                    }
                  });
                }
              }

            case 4: // Switch account (1, 2, or null)
              final target = [1, 2, null][rng.nextInt(3)];
              c.directSwitch(target, clearEntitlement: rng.nextBool());
              if (target != null && rng.nextBool()) {
                c.aiEntitlement = AiEntitlementState(_entitlementJson(target));
                c.notifyListeners();
              }
              await tester.pump();

            case 5: // Trial claim (may hang) -> must free button after limit
              if (c.accountUser != null) {
                unawaited(runAiTrialClaim(c));
                await tester.pump();
                await tester.pump(const Duration(milliseconds: 70));
                await tester.pump();
                final flight = aiBillingFlightOf(c);
                if (c.claimingAiTrial || flight.action != null) {
                  record(
                    'stuck_button',
                    'run=$run step=$step trial stuck claiming=${c.claimingAiTrial} action=${flight.action}',
                  );
                }
              }

            case 6: // Simulate app restart (new controller + service)
              totalRestarts++;
              verifiedConfirmed.removeWhere((id) => !finished.contains(id));
              c.billingService.dispose();
              c.dispose();
              final restartAcct = rng.nextBool() ? 1 : 2;
              c = _OwnerTestController(
                channel: billingChannel,
                platform: platform,
                initialAccount: restartAcct,
              );
              bindFlight();
              core.currentAccountId = () => c.accountUser?.id ?? 0;
              await tester.pump();

            case 7: // Resolve a late verify/finish/claim gate
              if (openVerifyGates.isNotEmpty) {
                final g = openVerifyGates.removeAt(0);
                if (!g.isCompleted) g.complete();
              }
              if (openFinishGates.isNotEmpty) {
                final g = openFinishGates.removeAt(0);
                if (!g.isCompleted) g.complete();
              }
              if (openClaimGates.isNotEmpty) {
                final g = openClaimGates.removeAt(0);
                if (!g.isCompleted) g.complete('{}');
              }
              await tester.pump();
          }
        }

        // Recovery phase (WITHOUT restarting app!): every paid order still in storeOrders
        // MUST be recoverable by its owner via runAiStoreRestore!
        recoveryMode = true;
        core.failFetch = false;
        for (final acct in [1, 2]) {
          c.accountUser = AccountUserDto(id: acct);
          c.aiEntitlement = AiEntitlementState(_entitlementJson(acct));
          c.notifyListeners();
          await tester.pump();
          unawaited(runAiStoreRestore(c));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 70));
          await tester.pump();
        }

        // Check every paid order in this run!
        for (final remaining in storeOrders.entries) {
          record(
            'lost_or_trapped_paid_order',
            'run=$run order=${remaining.key} owner=${remaining.value.owner} credited=${credited[remaining.key]} finished=${finished.contains(remaining.key)}',
          );
        }

        c.billingService.dispose();
        c.dispose();
        messenger.setMockMethodCallHandler(ch, null);
      }

      final totalViolations = violations.values.fold<int>(0, (a, b) => a + b);
      // ignore: avoid_print
      print(
        'ROUND3_WALK runs=360 steps=$totalSteps paidOrders=$totalPaidOrders overlaps=$totalOverlaps restarts=$totalRestarts totalViolations=$totalViolations breakdown=$violations samples=$samples',
      );
      expect(
        totalViolations,
        0,
        reason: 'violations=$violations samples=$samples',
      );
    },
  );
}
