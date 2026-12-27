import 'dart:async';

import 'package:flutter/foundation.dart' show immutable, visibleForTesting;
import 'package:flutter/services.dart';

import '../app/controller.dart' show AppController, errorText;
import 'order_book.dart';

export 'order_book.dart' show StoreOrderBook, StoreOrderEntry, StoreOrderState;

Duration _storeRestoreTimeout = const Duration(seconds: 45);
Duration get storeBillingRestoreTimeout => _storeRestoreTimeout;

@visibleForTesting
set storeBillingRestoreTimeout(Duration value) => _storeRestoreTimeout = value;

class StoreRestoreTimeoutException extends TimeoutException {
  StoreRestoreTimeoutException([
    super.message = '应用商店响应较慢，可切换其他操作或稍后重试恢复购买。',
    super.duration,
  ]);
}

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

@immutable
class UnverifiedStoreOrder {
  const UnverifiedStoreOrder({required this.orderId, required this.productId});
  final String orderId, productId;
}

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

@immutable
class StoreRestoreReport {
  const StoreRestoreReport({
    required this.restored,
    required this.failed,
    required this.foreign,
    this.lastError,
  });

  final int restored, failed, foreign;
  final String? lastError;
}

typedef StoreRestoreNotice = ({Object accountId, StoreRestoreReport report});

abstract class BillingService {
  BillingService(this.controller);
  final AppController controller;
  bool get isStoreChannel;
  Future<Map<String, String>> loadProducts(List<String> ids);
  Future<int> restorePurchases();
  List<UnverifiedStoreOrder> openOrdersFor(Object? accountId) => const [];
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
  final _books = <Object, StoreOrderBook>{};
  final _speakers = <Object, Set<String>>{};
  final _refreshes = <Object, Future<void>>{};
  final _restoreNotices = StreamController<StoreRestoreNotice>.broadcast();
  final _timers = <Timer>{};
  bool _disposed = false, _listening = false;
  Object? _updatesAccountId;
  String? _updatesAccountToken;

  @override
  bool get isStoreChannel => true;
  Stream<StoreRestoreNotice> get restoreNotices => _restoreNotices.stream;

  StoreOrderBook _bookFor(Object accountId) => _books.putIfAbsent(
    accountId,
    () => StoreOrderBook(
      canVerify: () => !_disposed && controller.accountUser?.id == accountId,
      verify: (entry) => _verifyOrder(accountId, entry),
      finish: (entry) => finalizeInStore(entry.payload),
      onVerified: (_) {
        if (!_disposed && controller.accountUser?.id == accountId) {
          _refreshes[accountId] = controller.refreshAiEntitlement();
        }
      },
      onChanged: () {
        if (!_disposed) controller.notifyStoreOrdersChanged();
      },
      formatError: errorText,
    ),
  );

  @override
  List<UnverifiedStoreOrder> openOrdersFor(Object? accountId) {
    final book = accountId == null ? null : _books[accountId];
    if (book == null) return const [];
    return List.unmodifiable([
      for (final e in book.openOrders)
        UnverifiedStoreOrder(orderId: e.id, productId: e.productId),
    ]);
  }

  _StoreOwner? _ownerFromLoaded(Object accountId) {
    if (controller.accountUser?.id != accountId) return null;
    final entitlement = controller.aiEntitlementFor(accountId);
    final raw = (entitlement?.data['storeAccountTokens'] as Map?)?[accountKey];
    if (raw is! String || raw.isEmpty) return null;
    return (
      accountId: accountId,
      token: raw,
      planSlugs: {
        for (final p in entitlement!.plans)
          if (p[productKey] is String && p['slug'] is String)
            p[productKey] as String: p['slug'] as String,
      },
    );
  }

  Future<_StoreOwner?> _resolveOwner() async {
    final accountId = controller.accountUser?.id;
    if (accountId == null) return null;
    final loaded = _ownerFromLoaded(accountId);
    if (loaded != null) return loaded;
    await controller.ensureAiEntitlementLoaded();
    return _ownerFromLoaded(accountId);
  }

  bool _isForeignToken(Map<String, dynamic> purchase, _StoreOwner owner) {
    final token = purchase['accountToken'];
    return token is String &&
        token.isNotEmpty &&
        token.toLowerCase() != owner.token.toLowerCase();
  }

  String? orderKeyOf(Map<String, dynamic> purchase);
  String? orderAliasOf(Map<String, dynamic> purchase) => null;

  StoreOrderEntry? _addOrder(
    Map<String, dynamic> purchase, {
    required _StoreOwner owner,
    String fallbackProductId = '',
  }) {
    final id = orderKeyOf(purchase);
    if (id == null) return null;
    final productId = purchase['productId'] as String? ?? fallbackProductId;
    return _bookFor(owner.accountId).add(
      id,
      productId: productId,
      planSlug: owner.planSlugs[productId] ?? '',
      payload: purchase,
      alias: orderAliasOf(purchase),
      foreign: _isForeignToken(purchase, owner),
    );
  }

  Future<OrderVerifyResult> _verifyOrder(
    Object accountId,
    StoreOrderEntry entry,
  ) async {
    final purchase = entry.payload;
    final plan = _ownerFromLoaded(accountId)?.planSlugs[entry.productId] ??
        entry.planSlug;
    try {
      await verifyOnServer(purchase, plan);
      return OrderVerifyResult.verified;
    } catch (error) {
      final token = purchase['accountToken'];
      if ((token is! String || token.isEmpty) &&
          error.toString().contains('交易与当前账号不匹配')) {
        return OrderVerifyResult.foreign;
      }
      rethrow;
    }
  }

  void _onControllerChanged() {
    final accountId = controller.accountUser?.id;
    final owner = accountId == null ? null : _ownerFromLoaded(accountId);
    if (owner == null) {
      _updatesAccountId = _updatesAccountToken = null;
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
          _updatesAccountId = _updatesAccountToken = null;
          return;
        }
        final entry = _addOrder(
          Map<String, dynamic>.from(call.arguments as Map),
          owner: owner,
        );
        if (entry == null || !entry.isOpen) return;
        await _bookFor(owner.accountId).runOrder(
          entry.id,
          stepTimeout: storeBillingRestoreTimeout,
        );
        if (!_disposed && controller.accountUser?.id == owner.accountId) {
          await _refreshes.remove(owner.accountId);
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
        _updatesAccountId = _updatesAccountToken = null;
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final timer in List.of(_timers)) {
      timer.cancel();
    }
    _timers.clear();
    for (final book in _books.values) {
      book.dispose();
    }
    if (!_restoreNotices.isClosed) unawaited(_restoreNotices.close());
    if (_listening) {
      _listening = false;
      channel.setMethodCallHandler(null);
      controller.removeListener(_onControllerChanged);
      _updatesAccountId = _updatesAccountToken = null;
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
    } catch (error) {
      return StorePurchaseResult(
        StorePurchaseStatus.error,
        message: error is PlatformException && error.code == 'storekit_unverified'
            ? 'App Store 本地验签未通过，暂无法确认该笔交易，请稍后重试或点击「恢复购买」。'
            : errorText(error),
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
      _ => StorePurchaseResult(StorePurchaseStatus.error, code: purchase['code']),
    };
  }

  Future<StorePurchaseResult> _completePurchase(
    Map<String, dynamic> purchase, {
    required _StoreOwner owner,
    required String product,
  }) async {
    if (_isForeignToken(purchase, owner)) {
      return const StorePurchaseResult(StorePurchaseStatus.foreignAccount);
    }
    final entry = _addOrder(purchase, owner: owner, fallbackProductId: product);
    if (entry == null) {
      return const StorePurchaseResult(
        StorePurchaseStatus.error,
        message: '应用商店订单缺少交易编号。',
      );
    }
    if (controller.accountUser?.id != owner.accountId) {
      return const StorePurchaseResult(
        StorePurchaseStatus.paidUnverified,
        accountSwitched: true,
      );
    }
    final state = await _bookFor(owner.accountId).runOrder(
      entry.id,
      stepTimeout: storeBillingRestoreTimeout,
    );
    if (!_disposed && controller.accountUser?.id == owner.accountId) {
      await _refreshes.remove(owner.accountId);
    }
    return switch (state) {
      StoreOrderState.finished => const StorePurchaseResult(
        StorePurchaseStatus.verified,
      ),
      StoreOrderState.foreign => const StorePurchaseResult(
        StorePurchaseStatus.foreignAccount,
      ),
      StoreOrderState.seen || StoreOrderState.verified => StorePurchaseResult(
        StorePurchaseStatus.paidUnverified,
        message: entry.lastError,
      ),
    };
  }

  @override
  Future<int> restorePurchases() async =>
      (await restorePurchasesDetailed()).restored;

  Future<StoreRestoreReport> restorePurchasesDetailed({Duration? timeout}) async {
    final account = controller.accountUser?.id;
    if (account == null) throw StateError('请先登录。');
    final owner = await _resolveOwner();
    if (owner == null) {
      throw StateError(
        controller.accountUser?.id != account
            ? '账号已切换，请重试。'
            : '无法核对当前账号状态，请稍后重试。',
      );
    }

    final book = _bookFor(owner.accountId);
    final speaker = book.openIds;
    _speakers[owner.accountId] = speaker;
    final limit = timeout ?? storeBillingRestoreTimeout;

    Future<StoreRestoreReport> finishFrom(List<Map> rawPurchases) async {
      if (_disposed) {
        return const StoreRestoreReport(restored: 0, failed: 0, foreign: 0);
      }
      final returnedIds = <String>{};
      for (final raw in rawPurchases) {
        final entry = _addOrder(Map<String, dynamic>.from(raw), owner: owner);
        if (entry != null) returnedIds.add(entry.id);
      }
      _speakers[owner.accountId]?.addAll(returnedIds);
      if (controller.accountUser?.id != owner.accountId) {
        throw StateError('账号已切换，请重试。');
      }
      await book.runAllOpen(stepTimeout: limit);
      if (_disposed) {
        return const StoreRestoreReport(restored: 0, failed: 0, foreign: 0);
      }
      final isSpeaker = identical(_speakers[owner.accountId], speaker);
      if (controller.accountUser?.id == owner.accountId) {
        await _refreshes.remove(owner.accountId);
      }
      final open = book.openOrders;
      final considered = isSpeaker ? speaker : {...speaker, ...returnedIds};
      final report = StoreRestoreReport(
        restored: considered
            .where((id) => book[id]?.state == StoreOrderState.finished)
            .length,
        failed: open.length,
        foreign: returnedIds
            .where((id) => book[id]?.state == StoreOrderState.foreign)
            .length,
        lastError: open.isEmpty ? null : open.last.lastError,
      );
      if (isSpeaker &&
          !_disposed &&
          controller.accountUser?.id == owner.accountId &&
          !_restoreNotices.isClosed) {
        _restoreNotices.add((accountId: owner.accountId, report: report));
      }
      return report;
    }

    final wait = Completer<List<Map>?>();
    var timedOut = false;
    late final Timer timer;
    timer = Timer(limit, () {
      timedOut = true;
      _timers.remove(timer);
      if (!wait.isCompleted) {
        wait.completeError(
          StoreRestoreTimeoutException('应用商店响应较慢，可切换其他操作或稍后重试恢复购买。', limit),
        );
      }
    });
    _timers.add(timer);

    unawaited(
      Future<List<Map>?>.sync(
        () => channel.invokeListMethod<Map>('restorePurchases'),
      ).then(
        (raw) {
          timer.cancel();
          _timers.remove(timer);
          if (!timedOut) {
            if (!wait.isCompleted) wait.complete(raw);
          } else {
            unawaited(finishFrom(raw ?? const []).then<void>((_) {}, onError: (_) {}));
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          timer.cancel();
          _timers.remove(timer);
          if (!timedOut && !wait.isCompleted) wait.completeError(error, stackTrace);
        },
      ),
    );
    return finishFrom(await wait.future ?? const []);
  }

  Future<void> verifyOnServer(Map<String, dynamic> purchase, String plan);
  Future<void> finalizeInStore(Map<String, dynamic> purchase);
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
  String? orderKeyOf(Map<String, dynamic> purchase) {
    final id = purchase['transactionId'];
    return id is String && id.isNotEmpty ? id : null;
  }

  @override
  Future<void> verifyOnServer(Map<String, dynamic> purchase, String plan) =>
      controller.verifyApplePurchase(purchase['signedTransaction'] as String, plan);

  @override
  Future<void> finalizeInStore(Map<String, dynamic> purchase) =>
      channel.invokeMethod<void>('finishTransaction', {
        'transactionId': purchase['transactionId'],
      });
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
  String? orderKeyOf(Map<String, dynamic> purchase) {
    final token = purchase['purchaseToken'];
    if (token is! String || token.isEmpty) return null;
    final orderId = purchase['orderId'];
    return orderId is String && orderId.isNotEmpty ? '$token:$orderId' : token;
  }

  @override
  String? orderAliasOf(Map<String, dynamic> purchase) =>
      switch ((purchase['purchaseToken'], purchase['orderId'])) {
        (final String t, final String o) when t.isNotEmpty && o.isNotEmpty => t,
        _ => null,
      };

  @override
  Future<void> verifyOnServer(Map<String, dynamic> purchase, String plan) =>
      controller.verifyGooglePurchase(
        purchase['purchaseToken'] as String,
        purchase['productId'] as String,
        plan,
      );

  @override
  Future<void> finalizeInStore(Map<String, dynamic> purchase) =>
      channel.invokeMethod<void>('acknowledgePurchase', {
        'purchaseToken': purchase['purchaseToken'],
      });
}
