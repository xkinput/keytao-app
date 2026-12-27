import 'dart:async';

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter/services.dart';

import '../app/controller.dart' show AppController, errorText;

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

/// Exhaustive outcome of a [StoreBillingService.purchase] call.
enum StorePurchaseStatus {
  verified,
  paidUnverified,
  foreignAccount,
  pending,
  cancelled,
  error,
}

@immutable
class StorePurchaseResult {
  const StorePurchaseResult(
    this.status, {
    this.message,
    this.code,
    this.accountSwitched = false,
  });

  final StorePurchaseStatus status;
  final String? message;
  final Object? code;
  final bool accountSwitched;

  bool get isAlreadyOwned =>
      status == StorePurchaseStatus.error && (code == 7 || code == '7');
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

typedef _StoreOwner = ({
  Object accountId,
  String token,
  Map<String, String> planSlugs,
});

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
  final _verifying = <(Object, String), Future<_CompleteOutcome>>{};
  bool _listening = false;
  Object? _updatesAccountId;
  String? _updatesAccountToken;

  @override
  bool get isStoreChannel => true;

  _StoreOwner? _ownerFromLoaded(Object accountId) {
    if (controller.accountUser?.id != accountId) return null;
    final entitlement = controller.aiEntitlementFor(accountId);
    final raw =
        (entitlement?.data['storeAccountTokens'] as Map?)?[accountKey];
    if (raw is! String || raw.isEmpty) return null;
    final planSlugs = <String, String>{
      for (final p in entitlement!.plans)
        if (p[productKey] is String && p['slug'] is String)
          p[productKey] as String: p['slug'] as String,
    };
    return (accountId: accountId, token: raw, planSlugs: planSlugs);
  }

  Future<_StoreOwner?> _resolveOwner() async {
    final accountId = controller.accountUser?.id;
    if (accountId == null) return null;
    final loaded = _ownerFromLoaded(accountId);
    if (loaded != null) return loaded;
    await controller.ensureAiEntitlementLoaded();
    return _ownerFromLoaded(accountId);
  }

  String? _orderIdOf(Map<String, dynamic> purchase) {
    final raw = purchase['transactionId'] ?? purchase['purchaseToken'];
    return raw is String && raw.isNotEmpty ? raw : null;
  }

  _OrderOwnership _ownershipOf(
    Map<String, dynamic> purchase,
    _StoreOwner owner,
  ) {
    final orderToken = purchase['accountToken'];
    if (orderToken is! String || orderToken.isEmpty) {
      return _OrderOwnership.unknown;
    }
    return orderToken.toLowerCase() == owner.token.toLowerCase()
        ? _OrderOwnership.mine
        : _OrderOwnership.foreign;
  }

  void _onControllerChanged() {
    final accountId = controller.accountUser?.id;
    final owner = accountId == null ? null : _ownerFromLoaded(accountId);
    if (owner == null) {
      _updatesAccountId = null;
      _updatesAccountToken = null;
      return;
    }
    if (_updatesAccountId == owner.accountId &&
        _updatesAccountToken == owner.token) {
      return;
    }
    _updatesAccountId = owner.accountId;
    _updatesAccountToken = owner.token;
    unawaited(_startUpdates(owner.accountId, owner.token));
  }

  @override
  void listenForUpdates() {
    if (!_listening) {
      _listening = true;
      channel.setMethodCallHandler((call) async {
        if (call.method != 'transactionUpdated') return;
        final owner = await _resolveOwner();
        if (owner == null) {
          _updatesAccountId = null;
          _updatesAccountToken = null;
          return;
        }
        try {
          await _complete(
            Map<String, dynamic>.from(call.arguments as Map),
            owner: owner,
          );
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

  Future<StorePurchaseResult> purchase(String product) async {
    final owner = await _resolveOwner();
    if (owner == null) {
      return const StorePurchaseResult(
        StorePurchaseStatus.error,
        message: '当前账号无法使用应用商店支付。',
      );
    }
    final Map<String, dynamic>? purchase;
    try {
      purchase = await channel.invokeMapMethod<String, dynamic>(
        'purchase',
        {'productId': product, accountArgument: owner.token},
      );
    } on PlatformException catch (error) {
      if (error.code == 'storekit_unverified') {
        return const StorePurchaseResult(
          StorePurchaseStatus.error,
          message: 'App Store 本地验签未通过，暂无法确认该笔交易，请稍后重试或点击「恢复购买」。',
        );
      }
      return StorePurchaseResult(
        StorePurchaseStatus.error,
        message: errorText(error),
      );
    } catch (error) {
      return StorePurchaseResult(
        StorePurchaseStatus.error,
        message: errorText(error),
      );
    }
    if (purchase == null) {
      return const StorePurchaseResult(
        StorePurchaseStatus.error,
        message: '应用商店未返回购买结果。',
      );
    }
    return switch (purchase['status']) {
      'purchased' => _completePurchase(purchase, owner: owner, product: product),
      'pending' => const StorePurchaseResult(StorePurchaseStatus.pending),
      'cancelled' => const StorePurchaseResult(StorePurchaseStatus.cancelled),
      _ => StorePurchaseResult(
        StorePurchaseStatus.error,
        code: purchase['code'],
      ),
    };
  }

  Future<StorePurchaseResult> _completePurchase(
    Map<String, dynamic> purchase, {
    required _StoreOwner owner,
    required String product,
  }) async {
    final ownership = _ownershipOf(purchase, owner);
    if (ownership == _OrderOwnership.foreign) {
      return const StorePurchaseResult(StorePurchaseStatus.foreignAccount);
    }
    final orderId = _orderIdOf(purchase);
    if (orderId == null) {
      return const StorePurchaseResult(
        StorePurchaseStatus.error,
        message: '应用商店订单缺少交易编号。',
      );
    }
    controller.markUnverifiedStoreOrder(
      owner.accountId,
      orderId: orderId,
      productId: purchase['productId'] as String? ?? product,
    );
    if (controller.accountUser?.id != owner.accountId) {
      return const StorePurchaseResult(
        StorePurchaseStatus.paidUnverified,
        accountSwitched: true,
      );
    }
    try {
      return switch (await _complete(
        purchase,
        owner: owner,
        fallbackProductId: product,
      )) {
        _CompleteOutcome.verified => const StorePurchaseResult(
          StorePurchaseStatus.verified,
        ),
        _CompleteOutcome.foreign => const StorePurchaseResult(
          StorePurchaseStatus.foreignAccount,
        ),
      };
    } catch (error) {
      return StorePurchaseResult(
        StorePurchaseStatus.paidUnverified,
        message: errorText(error),
      );
    }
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
    final owner = await _resolveOwner();
    if (owner == null) {
      if (controller.accountUser?.id != account) {
        throw StateError('账号已切换，请重试。');
      }
      throw StateError('无法核对当前账号状态，请稍后重试。');
    }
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
      if (controller.accountUser?.id != owner.accountId) {
        throw StateError('账号已切换，请重试。');
      }
      try {
        switch (await _complete(purchase, owner: owner)) {
          case _CompleteOutcome.verified:
            restored++;
          case _CompleteOutcome.foreign:
            foreign++;
        }
      } catch (error) {
        failed++;
        lastError = error.toString();
      }
    }

    if (controller.accountUser?.id == owner.accountId) {
      controller.reconcileUnverifiedStoreOrders(
        owner.accountId,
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

  Future<_CompleteOutcome> _complete(
    Map<String, dynamic> purchase, {
    required _StoreOwner owner,
    String fallbackProductId = '',
  }) async {
    final ownership = _ownershipOf(purchase, owner);
    if (ownership == _OrderOwnership.foreign) {
      return _CompleteOutcome.foreign;
    }
    final key = _orderIdOf(purchase);
    if (key == null) throw StateError('应用商店订单缺少交易编号。');

    final verifyKey = (owner.accountId, key);
    final existing = _verifying[verifyKey];
    if (existing != null) return existing;

    final productId = purchase['productId'] as String? ?? fallbackProductId;
    final planSlug = owner.planSlugs[productId] ?? '';

    controller.markUnverifiedStoreOrder(
      owner.accountId,
      orderId: key,
      productId: productId,
    );

    final operation = () async {
      try {
        await verifyAndFinalize(purchase, planSlug);
        controller.clearUnverifiedStoreOrder(owner.accountId, key);
        if (controller.accountUser?.id == owner.accountId) {
          await controller.refreshAiEntitlement();
        }
        return _CompleteOutcome.verified;
      } catch (error) {
        if (ownership == _OrderOwnership.unknown &&
            error.toString().contains('交易与当前账号不匹配')) {
          controller.clearUnverifiedStoreOrder(owner.accountId, key);
          return _CompleteOutcome.foreign;
        }
        rethrow;
      }
    }();
    _verifying[verifyKey] = operation;
    try {
      return await operation;
    } finally {
      _verifying.remove(verifyKey);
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
