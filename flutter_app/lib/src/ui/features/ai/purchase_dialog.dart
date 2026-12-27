import 'dart:async';

import 'package:flutter/services.dart' show PlatformException;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart' show keytaoWordPlatformUrl;
import '../../../billing/billing_service.dart'
    show DirectBillingService, StoreBillingService;
import '../../app_icons.dart';
import '../../components/components.dart';
import '../account/login.dart';
import 'plan_billing_state.dart';
import 'plan_usage.dart';

// Glyphs already bundled in KeyTaoIcons (scripts/icon-glyphs.txt), requested
// for addition to app_icons.dart under shared_requests.
const _giftIcon = IconData(0xeb68, fontFamily: 'KeyTaoIcons');
const _receiptIcon = IconData(0xedfd, fontFamily: 'KeyTaoIcons');

Future<void>? _activeDialog;
NavigatorState? _activeNavigator;
ModalRoute<dynamic>? _activePurchaseRoute;
bool _openingPurchaseDialog = false;

Route<dynamic>? _topRoute(NavigatorState navigator) {
  Route<dynamic>? top;
  navigator.popUntil((route) {
    top = route;
    return true;
  });
  return top;
}

bool _isMenuPopupRoute(Route<dynamic> route) {
  if (route is! PopupRoute) return false;
  final name = route.runtimeType.toString();
  if (name.contains('Menu') || name.contains('Dropdown')) return true;
  var hasMenuLines = false;
  void visit(Element element) {
    if (hasMenuLines) return;
    if (element.widget is MenuLines) {
      hasMenuLines = true;
      return;
    }
    element.visitChildren(visit);
  }
  final ctx = route.subtreeContext;
  if (ctx is Element) visit(ctx);
  return hasMenuLines;
}

void _closeRouteOnly(NavigatorState navigator, ModalRoute<dynamic>? route) {
  if (!navigator.mounted || route == null || !route.isActive) return;
  if (route.isCurrent) {
    navigator.pop();
  } else {
    navigator.removeRoute(route);
  }
}

/// Opens the AI plan purchase window. Single-flight across rapid open/close
/// calls. Closes only 我的, the login dialog, menus, and any older purchase
/// window; any other dialog or form stays intact with its text and the
/// purchase window opens above it.
Future<void> showAiSubscriptionDialog(
  BuildContext context,
  AppController controller, {
  AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
}) {
  if (_openingPurchaseDialog && _activeDialog != null) {
    return _activeDialog!;
  }
  if (_activeDialog case final active?
      when _activeNavigator?.mounted == true &&
          _activePurchaseRoute != null &&
          _activePurchaseRoute!.isActive &&
          _activePurchaseRoute!.isCurrent) {
    return active;
  }
  final navigator = Navigator.of(context);
  final oldNavigator = _activeNavigator;
  final oldRoute = _activePurchaseRoute;
  _openingPurchaseDialog = true;
  _activePurchaseRoute = null;
  final future = _openSubscriptionDialog(
    navigator,
    controller,
    reason,
    oldNavigator: oldNavigator,
    oldRoute: oldRoute,
  );
  _activeDialog = future;
  _activeNavigator = navigator;
  return future.whenComplete(() {
    if (identical(_activeDialog, future)) {
      _activeDialog = null;
      _activeNavigator = null;
      _activePurchaseRoute = null;
      _openingPurchaseDialog = false;
    }
  });
}

Future<void> _openSubscriptionDialog(
  NavigatorState navigator,
  AppController controller,
  AiSubscriptionEntryReason reason, {
  NavigatorState? oldNavigator,
  ModalRoute<dynamic>? oldRoute,
}) async {
  try {
    closeAccountDialogIfOpen();
    if (oldNavigator != null && oldNavigator.mounted) {
      _closeRouteOnly(oldNavigator, oldRoute);
    }
    while (navigator.mounted) {
      final top = _topRoute(navigator);
      if (top == null || !_isMenuPopupRoute(top)) break;
      navigator.pop();
      if (!navigator.mounted || identical(_topRoute(navigator), top)) break;
    }
    if (!navigator.mounted || !navigator.context.mounted) return;
    unawaited(controller.refreshAiEntitlement());
    await showAppDialog<void>(
      navigator.context,
      large: true,
      builder: (context) =>
          AiSubscriptionDialog(controller: controller, entryReason: reason),
    );
  } finally {
    _openingPurchaseDialog = false;
  }
}

class AiSubscriptionDialog extends StatefulWidget {
  const AiSubscriptionDialog({
    super.key,
    required this.controller,
    this.entryReason = AiSubscriptionEntryReason.general,
  });

  final AppController controller;
  final AiSubscriptionEntryReason entryReason;

  @override
  State<AiSubscriptionDialog> createState() => _AiSubscriptionDialogState();
}

class _AiSubscriptionDialogState extends State<AiSubscriptionDialog> {
  final _code = TextEditingController();
  final _redeemFocus = FocusNode(debugLabel: 'AiRedeemCode');
  final _topAnchor = GlobalKey();
  final _redeemAnchor = GlobalKey();

  bool _yearly = false;
  bool _detailExpanded = false;
  bool _redeemExpanded = false;
  bool _refreshingEntitlement = false;
  late String _tier;
  String? _codeError;
  String? _catalogError;
  (Tone, String)? _notice;
  Object? _account;
  String? _catalogKey;
  bool _loadingCatalog = false;
  bool _catalogFailed = false;
  Map<String, String> _prices = {};

  AppController get c => widget.controller;
  AiBillingFlight get _flight => aiBillingFlightOf(c);
  AiBillingAction? get _busyAction =>
      _flight.action ?? (c.claimingAiTrial ? AiBillingAction.trial : null);
  bool get _busy => _busyAction != null;

  StoreBillingService? get _store => switch (c.billingService) {
    final StoreBillingService service => service,
    _ => null,
  };
  DirectBillingService get _direct => c.billingService as DirectBillingService;

  @override
  void initState() {
    super.initState();
    _account = c.accountUser?.id;
    _tier = aiPlanTierId(c.aiEntitlement) ?? 'pro';
    c.addListener(_accountChanged);
    _flight.listeners.add(_onFlightChanged);
    _flight.onDialogOutcome = _handleOutcome;
    _flight.onRedeemSuccess = _handleRedeemSuccess;
    final queued = _flight.takePendingOutcome(_account);
    if (queued != null) {
      _notice = (queued.tone, queued.message);
    }
    _loadCatalog();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route != null && route.isActive) {
      _activePurchaseRoute = route;
      _openingPurchaseDialog = false;
    }
  }

  @override
  void dispose() {
    c.removeListener(_accountChanged);
    _flight.listeners.remove(_onFlightChanged);
    if (_flight.onDialogOutcome == _handleOutcome) {
      _flight.onDialogOutcome = null;
    }
    if (_flight.onRedeemSuccess == _handleRedeemSuccess) {
      _flight.onRedeemSuccess = null;
    }
    _code.dispose();
    _redeemFocus.dispose();
    super.dispose();
  }

  void _onFlightChanged() {
    if (mounted) setState(() {});
  }

  void _handleRedeemSuccess() {
    if (!mounted) return;
    _code.clear();
    setState(() {
      _redeemExpanded = false;
      _codeError = null;
    });
  }

  bool _handleOutcome(AiBillingOutcome outcome) {
    if (!isBillingRouteActive(context)) return false;
    if (outcome.isToast) {
      if (_notice != null) setState(() => _notice = null);
      showToast(context, outcome.message);
      return true;
    }
    if (outcome.isRedeemError && _redeemExpanded) {
      setState(() => _codeError = outcome.message);
      _scrollTo(_redeemAnchor, end: true);
      return true;
    }
    _setNotice(outcome.tone, outcome.message);
    return true;
  }

  void _accountChanged() {
    _loadCatalog();
    final current = c.accountUser?.id;
    if (_account == current) return;
    _account = current;
    final queued = _flight.takePendingOutcome(current);
    _code.clear();
    if (!mounted) return;
    setState(() {
      _codeError = null;
      _catalogError = null;
      _notice = queued == null ? null : (queued.tone, queued.message);
    });
  }

  void _scrollTo(GlobalKey key, {bool end = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = key.currentContext;
      if (ctx != null && ctx.mounted) {
        unawaited(
          Scrollable.ensureVisible(
            ctx,
            alignment: end ? 1.0 : 0.0,
            duration: AppMotion.of(ctx, AppMotion.fast),
          ),
        );
      }
    });
  }

  void _setNotice(Tone tone, String message) {
    if (!mounted) return;
    setState(() => _notice = (tone, message));
    _scrollTo(_topAnchor);
  }

  Future<void> _loadCatalog({bool force = false}) async {
    final store = _store;
    if (store == null) return;
    final ids =
        (c.aiEntitlement?.plans ?? const <Map<String, dynamic>>[])
            .map((p) => p[store.productKey])
            .whereType<String>()
            .toSet()
            .toList()
          ..sort();
    final key = ids.join(',');
    if (!force && _catalogKey == key) return;
    _catalogKey = key;
    _prices = {};
    _catalogFailed = false;
    _catalogError = null;
    if (mounted) {
      setState(() => _loadingCatalog = ids.isNotEmpty);
    } else {
      _loadingCatalog = ids.isNotEmpty;
    }
    if (ids.isEmpty) return;
    try {
      final prices = await store.loadProducts(ids);
      if (mounted && _catalogKey == key) {
        setState(() {
          _prices = prices;
          _loadingCatalog = false;
          _catalogFailed = prices.isEmpty;
          _catalogError = null;
        });
      }
    } catch (error) {
      if (mounted && _catalogKey == key) {
        setState(() {
          _loadingCatalog = false;
          _catalogFailed = true;
          _catalogError = errorText(error);
        });
        _scrollTo(_topAnchor);
      }
    }
  }

  Future<void> _run(
    AiBillingAction kind,
    Future<void> Function(Object? startAccount) action,
  ) async {
    final flight = _flight;
    if (flight.action != null || c.claimingAiTrial) return;
    final startAccount = c.accountUser?.id;
    flight.action = kind;
    if (mounted) {
      setState(() => _notice = null);
    }
    flight.notify();
    try {
      await action(startAccount);
    } catch (error) {
      flight.deliver(
        c,
        AiBillingOutcome(
          accountId: startAccount,
          tone: Tone.error,
          message: errorText(error),
        ),
      );
    } finally {
      if (flight.action == kind) {
        flight.action = null;
      }
      flight.notify();
    }
  }

  Future<void> _claimTrial() async {
    if (mounted) setState(() => _notice = null);
    await runAiTrialClaim(c);
  }

  Future<void> _storePurchase(String product) async {
    final flight = _flight;
    if (flight.action != null || c.claimingAiTrial) return;
    if (flight.activeProducts.contains(product)) {
      _setNotice(Tone.accent, '该方案购买正在等待应用商店响应，请勿重复购买。');
      return;
    }
    final startAccount = c.accountUser?.id;
    flight.action = AiBillingAction.buy;
    flight.activeProducts.add(product);
    if (mounted) setState(() => _notice = null);
    flight.notify();

    var timedOut = false;
    var triggerRestoreForAlreadyOwned = false;
    final timer = Timer(aiBillingPurchaseTimeout, () {
      timedOut = true;
      if (flight.action == AiBillingAction.buy) {
        flight.action = null;
      }
      flight.deliver(
        c,
        AiBillingOutcome(
          accountId: startAccount,
          tone: Tone.accent,
          message: '应用商店响应较慢，可切换其他操作或稍后点击「恢复购买」同步结果。',
        ),
      );
      flight.notify();
    });

    try {
      final result = await _store!.purchase(product);
      timer.cancel();
      final status = result['status'];
      final code = result['code'];
      if (status == 'error' && (code == 7 || code == '7')) {
        triggerRestoreForAlreadyOwned = true;
      } else {
        switch (status) {
          case 'purchased':
            flight.deliver(
              c,
              AiBillingOutcome(
                accountId: startAccount,
                tone: Tone.accent,
                message: '订阅已同步。',
                isToast: true,
              ),
            );
          case 'pending':
            flight.deliver(
              c,
              AiBillingOutcome(
                accountId: startAccount,
                tone: Tone.accent,
                message: '购买等待确认。',
              ),
            );
          case 'cancelled':
            flight.deliver(
              c,
              AiBillingOutcome(
                accountId: startAccount,
                tone: Tone.accent,
                message: '购买已取消。',
              ),
            );
          default:
            flight.deliver(
              c,
              AiBillingOutcome(
                accountId: startAccount,
                tone: Tone.error,
                message: '应用商店购买失败，请重试。',
              ),
            );
        }
      }
    } catch (error) {
      timer.cancel();
      if (error is PlatformException && error.code == 'storekit_unverified') {
        flight.deliver(
          c,
          AiBillingOutcome(
            accountId: startAccount,
            tone: Tone.error,
            message: 'App Store 本地验签未通过，暂无法确认该笔交易，请稍后重试或点击「恢复购买」。',
          ),
        );
        return;
      }
      final raw = errorText(error);
      final isAccountSwitch = raw.contains('账号已切换，请恢复购买');
      final hasOrder =
          startAccount != null &&
          c.unverifiedStoreOrdersFor(startAccount).isNotEmpty;
      final message =
          !hasOrder || isAccountSwitch || raw.contains('恢复购买')
          ? raw
          : '$raw 如已完成扣款，请点击「恢复购买」或稍后刷新额度。';
      flight.deliver(
        c,
        AiBillingOutcome(
          accountId: startAccount,
          tone: Tone.error,
          message: message,
          isAccountSwitch: isAccountSwitch,
        ),
      );
    } finally {
      timer.cancel();
      flight.activeProducts.remove(product);
      if (!timedOut && flight.action == AiBillingAction.buy) {
        flight.action = null;
      }
      flight.notify();
    }

    if (triggerRestoreForAlreadyOwned) {
      if (mounted && _notice != null) setState(() => _notice = null);
      if (startAccount == c.accountUser?.id) {
        await runAiStoreRestore(c);
      }
    }
  }

  Future<void> _restore() async {
    if (mounted) setState(() => _notice = null);
    await runAiStoreRestore(c);
  }

  Future<void> _openWebBilling([String fragment = '']) =>
      _run(AiBillingAction.web, (_) async {
        final cycle = _yearly ? 'yearly' : 'monthly';
        final url =
            '$keytaoWordPlatformUrl/billing?from=app&tier=$_tier&cycle=$cycle$fragment';
        c.markPendingWebBillingSync();
        if (!await c.open(url)) {
          throw StateError('无法打开系统浏览器，请手动访问 $url');
        }
      });

  void _toggleRedeem() {
    setState(() {
      _redeemExpanded = !_redeemExpanded;
      _codeError = null;
    });
    if (_redeemExpanded) {
      _scrollTo(_redeemAnchor, end: true);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _redeemFocus.requestFocus();
      });
    }
  }

  Future<void> _redeemCode() async {
    if (_busy) return;
    final code = _code.text.trim();
    if (code.isEmpty) {
      setState(() => _codeError = '请输入兑换码。');
      _scrollTo(_redeemAnchor, end: true);
      _redeemFocus.requestFocus();
      return;
    }
    if (c.accountUser == null) {
      setState(() => _codeError = '请先登录。');
      _scrollTo(_redeemAnchor, end: true);
      _redeemFocus.requestFocus();
      return;
    }
    setState(() => _codeError = null);
    await _run(AiBillingAction.redeem, (startAccount) async {
      try {
        await _direct.redeem(code);
      } catch (error) {
        _flight.deliver(
          c,
          AiBillingOutcome(
            accountId: startAccount,
            tone: Tone.error,
            message: errorText(error),
            isRedeemError: true,
          ),
        );
        return;
      }
      if (startAccount != c.accountUser?.id) return;
      _flight.onRedeemSuccess?.call();
      _flight.deliver(
        c,
        AiBillingOutcome(
          accountId: startAccount,
          tone: Tone.accent,
          message: '兑换成功。',
          isToast: true,
        ),
      );
    });
  }

  Future<void> _refreshEntitlement() async {
    if (_refreshingEntitlement) return;
    setState(() => _refreshingEntitlement = true);
    try {
      await c.refreshAiEntitlement();
      await _loadCatalog(force: true);
    } finally {
      if (mounted) setState(() => _refreshingEntitlement = false);
    }
  }

  void _openLoginFromDialog(BuildContext context) {
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    final hostContext = navigator.context;
    final reason = widget.entryReason;
    _closeRouteOnly(navigator, route);
    unawaited(
      Future<void>.microtask(() async {
        if (!hostContext.mounted) return;
        await showAccountDialog(
          hostContext,
          c,
          onSignedIn: () {
            if (hostContext.mounted) {
              unawaited(showAiSubscriptionDialog(hostContext, c, reason: reason));
            }
          },
        );
      }),
    );
  }

  (String, String) _headerCopy(AiEntitlementState? entitlement) {
    final reason = switch (widget.entryReason) {
      AiSubscriptionEntryReason.general ||
      AiSubscriptionEntryReason.subscriptionRequired =>
        entitlement?.exhaustionReason ?? widget.entryReason,
      final value => value,
    };
    final allTotalUsed =
        entitlement == null ||
        (entitlement.totalAvailablePredict <= 0 &&
            entitlement.totalAvailableTransform <= 0);
    final allTodayUsed =
        entitlement == null ||
        (entitlement.todayAvailablePredict <= 0 &&
            entitlement.todayAvailableTransform <= 0);
    return switch (reason) {
      AiSubscriptionEntryReason.trialExpired
          when entitlement == null || !entitlement.active => (
        '你的 ${entitlement?.trialDays ?? 3} 天免费体验已结束',
        '选择方案，继续使用云端联想、纠错、润色与翻译。',
      ),
      AiSubscriptionEntryReason.trialExhausted when allTotalUsed => (
        '你的体验用量已用完',
        '选择方案，继续使用云端联想、纠错、润色与翻译。',
      ),
      AiSubscriptionEntryReason.dailyQuotaExceeded when allTodayUsed => (
        '今日 AI 用量已用完',
        '每日额度将于明日 00:00 重置。也可升级增加额度。',
      ),
      AiSubscriptionEntryReason.monthlyQuotaExceeded when allTotalUsed => (
        '本月 AI 用量已用完',
        '升级方案可增加每月额度。',
      ),
      _ when entitlement?.active == true => (
        'KeyTao AI 订阅',
        '查看当前计划、剩余额度与升级选项。',
      ),
      _ => ('KeyTao AI 订阅', '云端联想、上下文纠错、润色与翻译。'),
    };
  }

  static const _tierOrder = ['lite', 'pro', 'max'];

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final entitlement = c.aiEntitlement;
      final (title, subtitle) = _headerCopy(entitlement);
      final palette = AppPalette.of(context);
      final density = AppDensity.of(context);
      final compact = WidthClass.of(context) == WidthClass.compact;
      final phoneSheet = density.isTouch && compact;
      final store = _store;
      final signedOut = c.accountUser == null;
      final canClaimFresh =
          !signedOut &&
          entitlement != null &&
          entitlement.canClaimTrial &&
          !entitlement.hasBonusHistory;

      final cycle = _yearly ? 'yearly' : 'monthly';
      final allPlans = entitlement?.plans ?? const <Map<String, dynamic>>[];
      final cyclePlans = <String, Map<String, dynamic>>{
        for (final plan in allPlans)
          if (plan['billingCycle'] == cycle && plan['tier'] is String)
            plan['tier'] as String: plan,
      };
      final monthlyPlans = <String, Map<String, dynamic>>{
        for (final plan in allPlans)
          if (plan['billingCycle'] == 'monthly' && plan['tier'] is String)
            plan['tier'] as String: plan,
      };

      final orderedTiers = <String>[
        if (entitlement != null) ...[
          for (final tier in _tierOrder)
            if (cyclePlans.containsKey(tier)) tier,
          for (final tier in cyclePlans.keys)
            if (!_tierOrder.contains(tier)) tier,
        ] else if (signedOut) ...[
          ..._tierOrder,
        ],
      ];

      final activeTier = orderedTiers.contains(_tier)
          ? _tier
          : orderedTiers.contains('pro')
          ? 'pro'
          : (orderedTiers.isNotEmpty ? orderedTiers.first : _tier);
      if (activeTier != _tier && orderedTiers.isNotEmpty) {
        _tier = activeTier;
      }

      final selectedPlan = cyclePlans[_tier];
      final product = store == null
          ? null
          : selectedPlan?[store.productKey] as String?;
      final productStillPending =
          product != null && _flight.activeProducts.contains(product);
      final hasMissingStorePrice =
          store != null &&
          !_loadingCatalog &&
          (_catalogFailed ||
              (product != null && !_prices.containsKey(product)));
      final channels = store == null ? entitlement?.channels : null;
      final canRedeem =
          store == null && (channels == null || channels['redeemCode'] == true);

      final mainRank = !signedOut && !canClaimFresh
          ? ButtonRank.primary
          : ButtonRank.secondary;

      final footerActions = store != null
          ? <Widget>[
              AppButton(
                '恢复购买',
                busy: _busyAction == AiBillingAction.restore,
                onPress:
                    _busy || _flight.restoreInFlight || signedOut
                        ? null
                        : _restore,
              ),
              AppButton(
                c.billingChannel == BillingChannel.appStore
                    ? '通过 App Store 购买'
                    : '通过 Google Play 购买',
                rank: mainRank,
                busy: _busyAction == AiBillingAction.buy,
                onPress:
                    _busy ||
                        signedOut ||
                        product == null ||
                        productStillPending ||
                        !_prices.containsKey(product)
                    ? null
                    : () => _storePurchase(product),
              ),
            ]
          : <Widget>[
              AppButton(
                '查看我的订单',
                onPress: _busy ? null : () => _openWebBilling('#orders'),
              ),
              AppButton(
                '前往网页升级与管理',
                icon: compact ? null : AppIcons.externalLink,
                rank: mainRank,
                busy: _busyAction == AiBillingAction.web,
                onPress: _busy ? null : () => _openWebBilling(),
              ),
            ];

      final refreshFailedWithData =
          !signedOut && entitlement != null && c.aiEntitlementError != null;

      return Stack(
        children: [
          DialogPane(
            title: title,
            actions: footerActions,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s16,
              children: [
                Text(
                  key: _topAnchor,
                  subtitle,
                  style: AppType.body.copyWith(color: palette.muted),
                ),
                if (c.hasUnverifiedStoreOrders)
                  AiUnverifiedPaymentBanner(controller: c),
                if (_catalogError case final err?)
                  NoticeBanner(tone: Tone.error, title: err),
                if (_notice case (final tone, final text))
                  NoticeBanner(tone: tone, title: text),
                if (productStillPending &&
                    _busyAction != AiBillingAction.buy &&
                    _notice == null)
                  const NoticeBanner(
                    tone: Tone.accent,
                    title: '该方案购买正在等待应用商店响应，可切换其他操作或稍后点击「恢复购买」。',
                  ),
                if (refreshFailedWithData)
                  NoticeBanner(
                    tone: Tone.error,
                    title: c.aiEntitlementError!,
                    actions: [
                      AppButton(
                        '刷新用量',
                        icon: AppIcons.refresh,
                        busy: _refreshingEntitlement,
                        onPress: _busy ? null : _refreshEntitlement,
                      ),
                    ],
                  ),
                _buildUsageBlock(context, entitlement),
                _buildPlansSection(
                  context,
                  entitlement: entitlement,
                  orderedTiers: orderedTiers,
                  cyclePlans: cyclePlans,
                  monthlyPlans: monthlyPlans,
                  hasMissingStorePrice: hasMissingStorePrice,
                  canRedeem: canRedeem,
                ),
              ],
            ),
          ),
          Positioned(
            top: phoneSheet ? 14 : 20,
            right: phoneSheet ? 4 : 18,
            child: AppIconButton(
              AppIcons.x,
              label: '关闭',
              onPress: () => _closeRouteOnly(
                Navigator.of(context),
                ModalRoute.of(context),
              ),
            ),
          ),
        ],
      );
    },
  );

  Widget _buildUsageBlock(
    BuildContext context,
    AiEntitlementState? entitlement,
  ) {
    final palette = AppPalette.of(context);
    final muted = AppType.body.copyWith(color: palette.muted);

    if (c.accountUser == null) {
      return _OfferBox(
        icon: _giftIcon,
        title: '登录领取 3 天免费试用',
        action: AppButton(
          '登录',
          rank: ButtonRank.primary,
          onPress: c.bridgeReady && !_busy
              ? () => _openLoginFromDialog(context)
              : null,
        ),
      );
    }

    if (entitlement == null) {
      if (c.aiEntitlementError case final error?) {
        return _OfferBox(
          errorText: error,
          action: AppButton(
            '刷新用量',
            icon: AppIcons.refresh,
            busy: _refreshingEntitlement,
            onPress: _busy ? null : _refreshEntitlement,
          ),
        );
      }
      return Row(
        spacing: AppSpace.s8,
        children: [
          Spinner(size: AppIconSize.normal, color: palette.muted),
          Expanded(child: Text('正在读取 AI 用量…', style: muted)),
        ],
      );
    }

    if (entitlement.canClaimTrial && !entitlement.hasBonusHistory) {
      return _OfferBox(
        icon: _giftIcon,
        title: '免费开启 ${entitlement.trialDays} 天试用',
        subtitle:
            '${entitlement.data['trialPredictTotal']} 次联想 + '
            '${entitlement.data['trialTransformTotal']} 次润色',
        action: AppButton(
          '开启试用',
          rank: ButtonRank.primary,
          busy: _busyAction == AiBillingAction.trial,
          onPress: _busy ? null : _claimTrial,
        ),
      );
    }

    if (aiHasUsageMeters(entitlement)) {
      final expiry = aiExpiryLabel(context, entitlement);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          Row(
            spacing: AppSpace.s8,
            children: [
              Expanded(
                child: Wrap(
                  spacing: AppSpace.s12,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      aiPlanStatusHeader(entitlement),
                      style: AppType.strong,
                    ),
                    if (expiry != null)
                      Text(expiry, style: muted.merge(AppType.tabular)),
                  ],
                ),
              ),
              Transform.translate(
                offset: const Offset(AppSpace.s12, 0),
                child: AiUsageDetailToggle(
                  expanded: _detailExpanded,
                  onToggle: () =>
                      setState(() => _detailExpanded = !_detailExpanded),
                ),
              ),
            ],
          ),
          AiUsageMeters(
            entitlement: entitlement,
            expanded: _detailExpanded,
          ),
          if (entitlement.canClaimTrial)
            _OfferBox(
              icon: _giftIcon,
              title: '免费开启 ${entitlement.trialDays} 天试用',
              subtitle:
                  '${entitlement.data['trialPredictTotal']} 次联想 + '
                  '${entitlement.data['trialTransformTotal']} 次润色',
              action: AppButton(
                '开启试用',
                busy: _busyAction == AiBillingAction.trial,
                onPress: _busy ? null : _claimTrial,
              ),
            ),
        ],
      );
    }

    return Text(
      entitlement.unlimited
          ? 'AI 服务已激活 · 不限额度'
          : aiPlanStatusHeader(entitlement),
      style: muted,
    );
  }

  Widget _buildPlansSection(
    BuildContext context, {
    required AiEntitlementState? entitlement,
    required List<String> orderedTiers,
    required Map<String, Map<String, dynamic>> cyclePlans,
    required Map<String, Map<String, dynamic>> monthlyPlans,
    required bool hasMissingStorePrice,
    required bool canRedeem,
  }) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final wide = WidthClass.of(context) >= WidthClass.medium;
    final store = _store;
    final currentTier = aiPlanTierId(entitlement);

    final cyclePicker = Segmented<bool>(
      label: '计费周期',
      options: const {false: '月付', true: '年付'},
      value: _yearly,
      onChanged: _busy ? null : (yearly) => setState(() => _yearly = yearly),
    );

    Widget planGrid;
    if (entitlement == null && c.accountUser != null) {
      planGrid = c.aiEntitlementError != null
          ? Text(
              '暂未获取到方案价格，请刷新用量后重试。',
              style: AppType.body.copyWith(color: palette.muted),
            )
          : const Skeleton(lines: 3, label: '正在读取额度方案');
    } else if (orderedTiers.isEmpty) {
      planGrid = Text(
        '当前暂无可选方案。',
        style: AppType.body.copyWith(color: palette.muted),
      );
    } else {
      final options = [
        for (final tier in orderedTiers)
          _PlanOptionCard(
            key: ValueKey('ai-plan-$tier'),
            tier: tier,
            plan: cyclePlans[tier],
            monthlyPlan: monthlyPlans[tier],
            yearly: _yearly,
            selected: tier == _tier,
            isCurrent: currentTier == tier,
            enabled: !_busy,
            stacked: !wide,
            store: store,
            loadingCatalog: _loadingCatalog,
            storePrice: store == null || cyclePlans[tier] == null
                ? null
                : _prices[cyclePlans[tier]![store.productKey]],
            onSelect: () => setState(() => _tier = tier),
          ),
      ];
      planGrid = Semantics(
        container: true,
        explicitChildNodes: true,
        label: '额度方案',
        child: RadioGroup<String>(
          groupValue: _tier,
          onChanged: (next) {
            if (!_busy && next != null) setState(() => _tier = next);
          },
          child: wide
              ? IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: AppSpace.s8,
                    children: [for (final card in options) Expanded(child: card)],
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s8,
                  children: options,
                ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s12,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AppSpace.s8,
          runSpacing: AppSpace.s8,
          children: [
            Semantics(
              header: true,
              child: const Text('额度方案', style: AppType.title),
            ),
            Wrap(
              spacing: AppSpace.s8,
              runSpacing: AppSpace.s8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (hasMissingStorePrice)
                  AppButton(
                    '刷新价格',
                    rank: ButtonRank.ghost,
                    onPress: _busy ? null : () => _loadCatalog(force: true),
                  ),
                cyclePicker,
              ],
            ),
          ],
        ),
        planGrid,
        Text(
          store == null && c.pendingWebBillingSync
              ? '一次性购买，不自动续费；用量或周期用完即停，按需再买。完成后点击网页「返回 KeyTao App」或切回本应用即可自动同步额度。'
              : '一次性购买，不自动续费；用量或周期用完即停，按需再买。',
          style: AppType.body.copyWith(color: palette.muted),
        ),
        if (canRedeem)
          Column(
            key: _redeemAnchor,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Transform.translate(
                  offset: Offset(
                    density.isTouch ? -AppSpace.s16 : -AppSpace.s12,
                    0,
                  ),
                  child: AppButton(
                    _redeemExpanded ? '收起兑换码' : '兑换码激活',
                    key: const ValueKey('redeem-toggle'),
                    icon: _receiptIcon,
                    rank: ButtonRank.ghost,
                    expanded: _redeemExpanded,
                    onPress: _busy ? null : _toggleRedeem,
                  ),
                ),
              ),
              if (_redeemExpanded)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s8,
                  children: [
                    Flexible(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 240),
                        child: AppTextField(
                          label: '兑换码',
                          hideLabel: true,
                          placeholder: '兑换码',
                          controller: _code,
                          focusNode: _redeemFocus,
                          enabled: !_busy,
                          autocorrect: false,
                          error: _codeError,
                          textInputAction: TextInputAction.done,
                          onChanged: (_) {
                            if (_codeError != null) {
                              setState(() => _codeError = null);
                            }
                          },
                          onSubmitted: (_) => _redeemCode(),
                        ),
                      ),
                    ),
                    AppButton(
                      '确认兑换',
                      busy: _busyAction == AiBillingAction.redeem,
                      onPress: _busy ? null : _redeemCode,
                    ),
                  ],
                ),
            ],
          ),
      ],
    );
  }
}

/// Soft-tinted callout box (`.acc-offer`) for sign-in, free trial, or reload.
class _OfferBox extends StatelessWidget {
  const _OfferBox({
    this.icon,
    this.title,
    this.subtitle,
    this.errorText,
    required this.action,
  });

  final IconData? icon;
  final String? title;
  final String? subtitle;
  final String? errorText;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    final outer = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(AppSpace.s12),
      decoration: AppDecoration(
        gradient: outer.softFill,
        radius: AppRadius.md,
      ),
      child: PaletteScope(
        palette: outer.onTint,
        child: Builder(
          builder: (context) {
            final palette = AppPalette.of(context);
            final message = errorText != null
                ? Semantics(
                    liveRegion: true,
                    child: Text(
                      errorText!,
                      style: AppType.body.copyWith(color: palette.error),
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title!, style: AppType.strong),
                      if (subtitle case final sub?)
                        Text(
                          sub,
                          style: AppType.body.copyWith(color: palette.muted),
                        ),
                    ],
                  );
            return LayoutBuilder(
              builder: (context, constraints) {
                final narrow =
                    constraints.maxWidth < 260 ||
                    (constraints.maxWidth < 320 &&
                        MediaQuery.textScalerOf(context).scale(14) > 18);
                final tile = icon == null
                    ? null
                    : PaletteScope(
                        palette: outer,
                        child: IconTile.icon(icon!),
                      );
                final lead = Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: AppSpace.s12,
                  children: [
                    ?tile,
                    Expanded(child: message),
                  ],
                );
                if (narrow) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: AppSpace.s12,
                    children: [lead, action],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: AppSpace.s12,
                  children: [
                    ?tile,
                    Expanded(child: message),
                    action,
                  ],
                );
              },
            );
          },
        ),
      ),
    );
  }
}

/// One tier radio option (`.acc-plan`) inside the purchase dialog's radio group.
class _PlanOptionCard extends StatefulWidget {
  const _PlanOptionCard({
    super.key,
    required this.tier,
    required this.plan,
    required this.monthlyPlan,
    required this.yearly,
    required this.selected,
    required this.isCurrent,
    required this.enabled,
    required this.stacked,
    required this.store,
    required this.loadingCatalog,
    required this.storePrice,
    required this.onSelect,
  });

  final String tier;
  final Map<String, dynamic>? plan;
  final Map<String, dynamic>? monthlyPlan;
  final bool yearly;
  final bool selected;
  final bool isCurrent;
  final bool enabled;
  final bool stacked;
  final StoreBillingService? store;
  final bool loadingCatalog;
  final String? storePrice;
  final VoidCallback onSelect;

  @override
  State<_PlanOptionCard> createState() => _PlanOptionCardState();
}

class _PlanOptionCardState extends State<_PlanOptionCard>
    with RadioClient<String> {
  @override
  final focusNode = FocusNode(debugLabel: 'AiPlanOption');

  @override
  bool get tristate => false;

  @override
  String get radioValue => widget.tier;

  @override
  bool get enabled => widget.enabled;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    registry = RadioGroup.maybeOf<String>(context);
  }

  @override
  void dispose() {
    registry = null;
    focusNode.dispose();
    super.dispose();
  }

  static double _measureText(
    BuildContext context,
    String text,
    TextStyle style,
  ) =>
      TextPainter.computeMaxIntrinsicWidth(
        text: TextSpan(
          text: text,
          style: DefaultTextStyle.of(context).style.merge(style),
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      ).ceilToDouble();

  @override
  Widget build(BuildContext context) {
    final plan = widget.plan;
    final store = widget.store;
    final name = aiTierDisplayName(
      widget.tier,
      fallback: plan?['name'] as String?,
    );
    final badgeText = widget.isCurrent
        ? '当前计划'
        : widget.tier == 'pro'
        ? '推荐'
        : null;

    final int? priceFen = plan?['priceFen'] as int?;
    final String? directPrice = store == null && priceFen != null
        ? '¥${(priceFen / 100).toStringAsFixed(priceFen % 100 == 0 ? 0 : 2)}'
        : null;
    final String? knownPrice = store != null ? widget.storePrice : directPrice;
    final String priceFallback = store != null
        ? (widget.loadingCatalog ? '获取价格中…' : '暂不可用')
        : '登录后查看';

    final int? monthlyFen = widget.monthlyPlan?['priceFen'] as int?;
    final int? savePercent =
        widget.yearly &&
            store == null &&
            priceFen != null &&
            monthlyFen != null &&
            monthlyFen > 0
        ? ((1 - priceFen / (monthlyFen * 12)) * 100).round()
        : null;
    final saveLabel = savePercent != null && savePercent > 0
        ? '省 $savePercent%'
        : null;

    String quotaValue(Object? v) =>
        v is int ? aiFormatCount(context, v) : '${v ?? '—'}';

    final semanticsParts = <String>[
      name,
      ?badgeText,
      if (knownPrice != null)
        store == null
            ? '$knownPrice/${widget.yearly ? '年' : '月'}'
            : '$knownPrice，${widget.yearly ? '年付' : '月付'}'
      else
        '$priceFallback，${widget.yearly ? '年付' : '月付'}',
      ?saveLabel,
      if (plan != null)
        '联想 ${quotaValue(plan['dailyPredictLimit'])} 次/日，'
            '${quotaValue(plan['monthlyPredictLimit'])} 次/月',
      if (plan != null)
        '润色 ${quotaValue(plan['dailyTransformLimit'])} 次/日，'
            '${quotaValue(plan['monthlyTransformLimit'])} 次/月',
    ];

    return Pressable(
      label: semanticsParts.join('，'),
      button: false,
      bounce: false,
      checked: widget.selected,
      exclusive: true,
      selected: widget.selected,
      radius: AppRadius.md,
      focusNode: focusNode,
      onPress: widget.enabled
          ? () {
              if (!widget.selected) {
                registry?.onChanged(widget.tier);
                widget.onSelect();
              }
            }
          : null,
      builder: (context, state) {
        final basePalette = AppPalette.of(context);
        final selected = widget.selected;
        final border = selected
            ? basePalette.accentUi
            : state == PressState.hovered
            ? basePalette.controlBorder
            : basePalette.line;

        final inner = PaletteScope(
          palette: selected ? basePalette.onTint : basePalette,
          child: Builder(
            builder: (context) {
              final palette = AppPalette.of(context);
              final badge = widget.isCurrent
                  ? StatusBadge(
                      '当前计划',
                      tone: selected ? Tone.accent : Tone.success,
                    )
                  : widget.tier == 'pro'
                  ? const StatusBadge('推荐', tone: Tone.accent)
                  : null;
              final nameWidget = Wrap(
                spacing: AppSpace.s8,
                runSpacing: AppSpace.s4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(name, style: AppType.strong),
                  ?badge,
                ],
              );

              final priceStyle = AppType.pagePhone.merge(AppType.tabular);
              final unitStyle = AppType.body.copyWith(color: palette.muted);

              Widget buildPrice({required AlignmentGeometry alignment}) {
                if (knownPrice == null) {
                  return Text(priceFallback, style: unitStyle);
                }
                return FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: alignment,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    spacing: AppSpace.s4,
                    children: [
                      Text(knownPrice, style: priceStyle),
                      if (store == null)
                        Text(
                          '/${widget.yearly ? '年' : '月'}',
                          style: unitStyle,
                        ),
                      if (saveLabel != null)
                        Text(
                          saveLabel,
                          style: AppType.caption.copyWith(
                            color: palette.success,
                          ),
                        ),
                    ],
                  ),
                );
              }

              final quotaStyle = AppType.caption
                  .merge(AppType.tabular)
                  .copyWith(color: palette.muted);

              Widget quotaLine(String label, Object? daily, Object? monthly) {
                if (widget.stacked) {
                  return Wrap(
                    spacing: AppSpace.s12,
                    runSpacing: AppSpace.s2,
                    children: [
                      Text(label, style: quotaStyle),
                      Text('${quotaValue(daily)} 次/日', style: quotaStyle),
                      Text('${quotaValue(monthly)} 次/月', style: quotaStyle),
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s8,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 24),
                      child: Text(label, style: quotaStyle),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('${quotaValue(daily)} 次/日', style: quotaStyle),
                          Text('${quotaValue(monthly)} 次/月', style: quotaStyle),
                        ],
                      ),
                    ),
                  ],
                );
              }

              Widget header;
              if (!widget.stacked) {
                header = Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s4,
                  children: [
                    nameWidget,
                    buildPrice(alignment: AlignmentDirectional.centerStart),
                  ],
                );
              } else {
                header = LayoutBuilder(
                  builder: (context, constraints) {
                    final nameWidth =
                        _measureText(context, name, AppType.strong) +
                        (badgeText == null
                            ? 0
                            : AppSpace.s8 +
                                  _measureText(
                                    context,
                                    badgeText,
                                    AppType.label,
                                  ) +
                                  AppSpace.s8);
                    final priceWidth = knownPrice != null
                        ? _measureText(context, knownPrice, priceStyle) +
                              (store == null
                                  ? AppSpace.s4 +
                                        _measureText(
                                          context,
                                          '/${widget.yearly ? '年' : '月'}',
                                          unitStyle,
                                        )
                                  : 0) +
                              (saveLabel == null
                                  ? 0
                                  : AppSpace.s4 +
                                        _measureText(
                                          context,
                                          saveLabel,
                                          AppType.caption,
                                        ))
                        : _measureText(context, priceFallback, unitStyle);
                    final fitsInline =
                        nameWidth + AppSpace.s12 + priceWidth <=
                        constraints.maxWidth;
                    if (fitsInline) {
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        spacing: AppSpace.s12,
                        children: [
                          Expanded(child: nameWidget),
                          buildPrice(alignment: AlignmentDirectional.centerEnd),
                        ],
                      );
                    }
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: AppSpace.s4,
                      children: [
                        nameWidget,
                        buildPrice(alignment: AlignmentDirectional.centerStart),
                      ],
                    );
                  },
                );
              }

              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: AppSpace.s4,
                children: [
                  header,
                  if (plan != null) ...[
                    quotaLine(
                      '联想',
                      plan['dailyPredictLimit'],
                      plan['monthlyPredictLimit'],
                    ),
                    quotaLine(
                      '润色',
                      plan['dailyTransformLimit'],
                      plan['monthlyTransformLimit'],
                    ),
                  ],
                ],
              );
            },
          ),
        );

        return AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.fast),
          curve: AppMotion.ease,
          decoration: AppDecoration(
            color: basePalette.surfaceFill,
            gradient: selected ? basePalette.softFill : null,
            border: border,
            highlight: selected ? null : basePalette.highlight,
            radius: AppRadius.md,
          ),
          child: DecoratedBox(
            decoration: selected
                ? BoxDecoration(
                    border: Border.all(color: basePalette.accentUi, width: 1),
                    borderRadius: BorderRadius.circular(AppRadius.md - 1),
                  )
                : const BoxDecoration(),
            child: Padding(
              padding: const EdgeInsets.all(AppSpace.s12),
              child: inner,
            ),
          ),
        );
      },
    );
  }
}
