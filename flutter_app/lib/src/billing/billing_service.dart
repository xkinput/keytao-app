import 'dart:async';

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter/services.dart';

import '../app/controller.dart' show AppController;

enum BillingChannel {
  direct,
  appStore,
  googlePlay;

  static BillingChannel resolve(
    String value, {
    required bool isIos,
    required bool isAndroid,
  }) => switch (value) {
    'app_store' when isIos => appStore,
    'google_play' when isAndroid => googlePlay,
    _ => direct,
  };
}

/// Paid store order whose server verification has not yet succeeded.
@immutable
class UnverifiedStoreOrder {
  const UnverifiedStoreOrder({
    required this.orderId,
    required this.productId,
    required this.enteredSeq,
  });

  final String orderId;
  final String productId;
  final int enteredSeq;
}

/// Truthful summary of a [StoreBillingService.restorePurchasesDetailed] run.
@immutable
class StoreRestoreReport {
  const StoreRestoreReport({
    required this.restored,
    required this.failed,
    required this.foreign,
    this.lastError,
  });

  final int restored;
  final int failed;
  final int foreign;
  final String? lastError;
}

abstract class BillingService {
  BillingService(this.controller);
  final AppController controller;
  bool get isStoreChannel;
  Future<Map<String, String>> loadProducts(List<String> ids);
  Future<Map<String, dynamic>> purchase(
    String product, {
    String? paymentMethod,
  });
  Future<int> restorePurchases();
  void listenForUpdates() {}
  void dispose() {}
}

class DirectBillingService extends BillingService {
  DirectBillingService(super.controller);
  @override
  bool get isStoreChannel => false;
  @override
  Future<Map<String, String>> loadProducts(List<String> ids) async => {};
  @override
  Future<Map<String, dynamic>> purchase(
    String product, {
    String? paymentMethod,
  }) => controller.createAiCheckout(product, paymentMethod!);
  Future<Map<String, dynamic>> queryOrder(String order) =>
      controller.queryAiOrder(order);
  Future<void> redeem(String code) => controller.redeemAiCode(code);
  @override
  Future<int> restorePurchases() async => 0;
}

enum _OrderOwnership { mine, foreign, unknown }

enum _CompleteOutcome { verified, foreign }

abstract class StoreBillingService extends BillingService {
  StoreBillingService(
    super.controller,
    this.channel,
    this.accountKey,
    this.accountArgument,
    this.productKey,
  );
  final MethodChannel channel;
  final String accountKey, accountArgument, productKey;
  final _verifying = <String, Future<_CompleteOutcome>>{};
  bool _listening = false;
  Object? _updatesAccountId;
  String? _updatesAccountToken;

  @override
  bool get isStoreChannel => true;

  String? _currentAccountToken() {
    final raw =
        (controller.aiEntitlement?.data['storeAccountTokens']
            as Map?)?[accountKey];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  String? _orderIdOf(Map<String, dynamic> purchase) {
    final raw = purchase['transactionId'] ?? purchase['purchaseToken'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  _OrderOwnership _ownershipOf(Map<String, dynamic> purchase) {
    final orderToken = purchase['accountToken'];
    if (orderToken is! String || orderToken.isEmpty) {
      return _OrderOwnership.unknown;
    }
    final currentToken = _currentAccountToken();
    if (currentToken == null) return _OrderOwnership.foreign;
    return orderToken.toLowerCase() == currentToken.toLowerCase()
        ? _OrderOwnership.mine
        : _OrderOwnership.foreign;
  }

  void _onControllerChanged() {
    final accountId = controller.accountUser?.id;
    final token = _currentAccountToken();
    if (accountId == null) {
      _updatesAccountId = null;
      _updatesAccountToken = null;
      return;
    }
    if (token == null) return;
    if (_updatesAccountId == accountId && _updatesAccountToken == token) return;
    _updatesAccountId = accountId;
    _updatesAccountToken = token;
    unawaited(_startUpdates(accountId, token));
  }

  @override
  void listenForUpdates() {
    if (!_listening) {
      _listening = true;
      channel.setMethodCallHandler((call) async {
        if (call.method != 'transactionUpdated' ||
            controller.accountUser == null) {
          return;
        }
        try {
          await _complete(Map<String, dynamic>.from(call.arguments as Map));
        } catch (_) {
          // Unfinished orders of the signed-in account stay marked for Restore Purchases.
        }
      });
      controller.addListener(_onControllerChanged);
    }
    _onControllerChanged();
  }

  Future<void> _startUpdates(Object accountId, String token) async {
    try {
      await channel.invokeMethod<void>('startUpdates');
    } catch (_) {
      if (_updatesAccountId == accountId && _updatesAccountToken == token) {
        _updatesAccountId = null;
        _updatesAccountToken = null;
      }
    }
  }

  @override
  void dispose() {
    if (_listening) {
      _listening = false;
      channel.setMethodCallHandler(null);
      controller.removeListener(_onControllerChanged);
      _updatesAccountId = null;
      _updatesAccountToken = null;
    }
  }

  @override
  Future<Map<String, String>> loadProducts(List<String> ids) async {
    if (ids.isEmpty) return {};
    final products =
        await channel.invokeListMethod<Map>('loadProducts', {
          'productIds': ids,
        }) ??
        [];
    return {
      for (final p in products) p['productId'] as String: p['price'] as String,
    };
  }

  @override
  Future<Map<String, dynamic>> purchase(
    String product, {
    String? paymentMethod,
  }) async {
    final account = controller.accountUser?.id;
    final token = _currentAccountToken();
    if (account == null || token == null) {
      throw StateError('当前账号无法使用应用商店支付。');
    }
    final purchase = await channel.invokeMapMethod<String, dynamic>(
      'purchase',
      {'productId': product, accountArgument: token},
    );
    if (purchase == null) throw StateError('应用商店未返回购买结果。');
    if (purchase['status'] == 'purchased') {
      if (account != controller.accountUser?.id) {
        final orderId = _orderIdOf(purchase);
        if (orderId != null) {
          controller.markUnverifiedStoreOrder(
            account,
            orderId: orderId,
            productId: purchase['productId'] as String? ?? product,
          );
        }
        throw StateError('账号已切换，请恢复购买。');
      }
      await _complete(purchase);
    }
    return purchase;
  }

  @override
  Future<int> restorePurchases() async =>
      (await restorePurchasesDetailed()).restored;

  /// Restores all unfinished purchases for the signed-in account, continuing
  /// past foreign orders or per-order verification failures, and reconciles
  /// orders entered before this restore began.
  Future<StoreRestoreReport> restorePurchasesDetailed() async {
    final account = controller.accountUser?.id;
    if (account == null) throw StateError('请先登录。');
    final startedSeq = controller.unverifiedOrderSeq;
    final rawPurchases =
        await channel.invokeListMethod<Map>('restorePurchases') ?? [];
    final purchases = [
      for (final raw in rawPurchases) Map<String, dynamic>.from(raw),
    ];
    final returnedIds = <String>{
      for (final p in purchases) ?_orderIdOf(p),
    };

    var restored = 0;
    var failed = 0;
    var foreign = 0;
    String? lastError;

    for (final purchase in purchases) {
      if (account != controller.accountUser?.id) {
        throw StateError('账号已切换，请重试。');
      }
      try {
        final outcome = await _complete(purchase);
        if (outcome == _CompleteOutcome.verified) {
          restored++;
        } else {
          foreign++;
        }
      } catch (error) {
        failed++;
        lastError = error.toString();
      }
    }

    if (account == controller.accountUser?.id) {
      controller.reconcileUnverifiedStoreOrders(
        account,
        restoreStartedSeq: startedSeq,
        returnedOrderIds: returnedIds,
      );
    }

    return StoreRestoreReport(
      restored: restored,
      failed: failed,
      foreign: foreign,
      lastError: lastError,
    );
  }

  Future<_CompleteOutcome> _complete(Map<String, dynamic> purchase) async {
    final account = controller.accountUser?.id;
    if (account == null) return _CompleteOutcome.foreign;
    final ownership = _ownershipOf(purchase);
    if (ownership == _OrderOwnership.foreign) {
      return _CompleteOutcome.foreign;
    }
    final key = _orderIdOf(purchase);
    if (key == null) throw StateError('应用商店订单缺少交易编号。');

    final existing = _verifying[key];
    if (existing != null) return existing;

    final productId = purchase['productId'] as String? ?? '';
    final plans = controller.aiEntitlement?.plans ?? [];
    final plan = plans
        .where((p) => p[productKey] == productId)
        .firstOrNull;

    controller.markUnverifiedStoreOrder(
      account,
      orderId: key,
      productId: productId,
    );

    final operation = () async {
      try {
        await verifyAndFinalize(
          purchase,
          plan?['slug'] as String? ?? '',
        );
        controller.clearUnverifiedStoreOrder(account, key);
        await controller.refreshAiEntitlement();
        return _CompleteOutcome.verified;
      } catch (error) {
        if (ownership == _OrderOwnership.unknown &&
            error.toString().contains('交易与当前账号不匹配')) {
          controller.clearUnverifiedStoreOrder(account, key);
          return _CompleteOutcome.foreign;
        }
        rethrow;
      }
    }();
    _verifying[key] = operation;
    try {
      return await operation;
    } finally {
      _verifying.remove(key);
    }
  }

  Future<void> verifyAndFinalize(Map<String, dynamic> purchase, String plan);
}

class AppleStoreKitBillingService extends StoreBillingService {
  AppleStoreKitBillingService(AppController controller)
    : super(
        controller,
        const MethodChannel('keytao/billing/apple'),
        'apple',
        'appAccountToken',
        'appleProductId',
      );

  @override
  Future<void> verifyAndFinalize(
    Map<String, dynamic> purchase,
    String plan,
  ) async {
    await controller.verifyApplePurchase(
      purchase['signedTransaction'] as String,
      plan,
    );
    await channel.invokeMethod<void>('finishTransaction', {
      'transactionId': purchase['transactionId'],
    });
  }
}

class GooglePlayBillingService extends StoreBillingService {
  GooglePlayBillingService(AppController controller)
    : super(
        controller,
        const MethodChannel('keytao/billing/google'),
        'google',
        'obfuscatedAccountId',
        'googleProductId',
      );

  @override
  Future<void> verifyAndFinalize(
    Map<String, dynamic> purchase,
    String plan,
  ) async {
    await controller.verifyGooglePurchase(
      purchase['purchaseToken'] as String,
      purchase['productId'] as String,
      plan,
    );
    await channel.invokeMethod<void>('acknowledgePurchase', {
      'purchaseToken': purchase['purchaseToken'],
    });
  }
}
