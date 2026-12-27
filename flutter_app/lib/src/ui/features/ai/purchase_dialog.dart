import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart' show keytaoWordPlatformUrl;
import '../../../billing/billing_service.dart'
    show DirectBillingService, StoreBillingService;
import '../../app_icons.dart';
import '../../components/components.dart';
import '../account/login.dart';
import 'plan_usage.dart';

// Glyphs already bundled in KeyTaoIcons (scripts/icon-glyphs.txt), requested
// for addition to app_icons.dart under shared_requests.
const _giftIcon = IconData(0xeb68, fontFamily: 'KeyTaoIcons');
const _receiptIcon = IconData(0xedfd, fontFamily: 'KeyTaoIcons');

Future<void>? _activeDialog;
NavigatorState? _activeNavigator;

enum _SubAction { trial, buy, restore, web, redeem }

/// Tracks an in-flight billing call per controller so closing and reopening
/// the purchase window cannot start a duplicate purchase, restore, or redeem,
/// and results still surface to a reopened dialog.
class _InFlightBilling {
  _SubAction? action;
  Future<void>? future;
  final listeners = <VoidCallback>{};
  void Function(Tone tone, String message)? deliverNotice;
  void Function(String message)? deliverToast;

  void notify() {
    for (final listener in List.of(listeners)) {
      listener();
    }
  }
}

final _inFlightByController = Expando<_InFlightBilling>();

_InFlightBilling _inFlightOf(AppController controller) =>
    _inFlightByController[controller] ??= _InFlightBilling();

/// Opens the AI plan purchase window. Closes any open popup first so dialogs
/// never stack on top of each other.
Future<void> showAiSubscriptionDialog(
  BuildContext context,
  AppController controller, {
  AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
}) async {
  if (_activeDialog case final active? when _activeNavigator?.mounted == true) {
    return active;
  }
  final navigator = Navigator.of(context);
  final inPopup = ModalRoute.of(context) is PopupRoute;
  final hostContext = inPopup ? navigator.context : context;
  if (inPopup) {
    navigator.popUntil((route) => route is! PopupRoute);
  }
  if (!hostContext.mounted) return;
  unawaited(controller.refreshAiEntitlement());
  final result = showAppDialog<void>(
    hostContext,
    large: true,
    builder: (context) =>
        AiSubscriptionDialog(controller: controller, entryReason: reason),
  );
  _activeDialog = result;
  _activeNavigator = navigator;
  try {
    await result;
  } finally {
    if (identical(_activeDialog, result)) {
      _activeDialog = null;
      _activeNavigator = null;
    }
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
  bool _waitingWebReturn = false;
  late String _tier;
  String? _codeError;
  (Tone, String)? _notice;
  Object? _account;
  String? _catalogKey;
  bool _loadingCatalog = false;
  bool _catalogFailed = false;
  Map<String, String> _prices = {};

  AppController get c => widget.controller;
  _InFlightBilling get _inFlight => _inFlightOf(c);
  _SubAction? get _busyAction => _inFlight.action;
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
    _inFlight.listeners.add(_onInFlightChanged);
    _inFlight.deliverNotice = _setNotice;
    _inFlight.deliverToast = _showSuccessToast;
    _loadCatalog();
  }

  @override
  void dispose() {
    c.removeListener(_accountChanged);
    _inFlight.listeners.remove(_onInFlightChanged);
    if (_inFlight.deliverNotice == _setNotice) {
      _inFlight.deliverNotice = null;
    }
    if (_inFlight.deliverToast == _showSuccessToast) {
      _inFlight.deliverToast = null;
    }
    _code.dispose();
    _redeemFocus.dispose();
    super.dispose();
  }

  void _showSuccessToast(String message) {
    if (mounted) showToast(context, message);
  }

  void _onInFlightChanged() {
    if (mounted) setState(() {});
  }

  void _accountChanged() {
    _loadCatalog();
    final current = c.accountUser?.id;
    if (_account == current) return;
    _account = current;
    _code.clear();
    if (!mounted) return;
    setState(() {
      _codeError = null;
      _notice = null;
      _waitingWebReturn = false;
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
        });
      }
    } catch (error) {
      if (mounted && _catalogKey == key) {
        setState(() {
          _loadingCatalog = false;
          _catalogFailed = true;
          _notice = (Tone.error, errorText(error));
        });
        _scrollTo(_topAnchor);
      }
    }
  }

  Future<void> _run(_SubAction kind, Future<void> Function() action) async {
    final flight = _inFlight;
    if (flight.action != null) return;
    flight.action = kind;
    if (mounted) {
      setState(() => _notice = null);
    }
    flight.notify();
    final future = () async {
      try {
        await action();
      } catch (error) {
        flight.deliverNotice?.call(Tone.error, errorText(error));
      } finally {
        flight.action = null;
        flight.future = null;
        flight.notify();
      }
    }();
    flight.future = future;
    await future;
  }

  Future<void> _claimTrial() => _run(_SubAction.trial, () async {
    final account = c.accountUser?.id;
    await c.claimAiTrial();
    if (account != c.accountUser?.id) return;
    _inFlight.deliverToast?.call('已开启免费试用。');
  });

  Future<void> _storePurchase(String product) => _run(_SubAction.buy, () async {
    final account = c.accountUser?.id;
    final result = await _store!.purchase(product);
    if (account != c.accountUser?.id) return;
    switch (result['status']) {
      case 'purchased':
        _inFlight.deliverToast?.call('订阅已同步。');
      case 'pending':
        _inFlight.deliverNotice?.call(Tone.accent, '购买等待确认。');
      case 'cancelled':
        _inFlight.deliverNotice?.call(Tone.accent, '购买已取消。');
      default:
        _inFlight.deliverNotice?.call(Tone.error, '应用商店购买失败，请重试。');
    }
  });

  Future<void> _restore() => _run(_SubAction.restore, () async {
    final account = c.accountUser?.id;
    final count = await _store!.restorePurchases();
    if (account != c.accountUser?.id) return;
    if (count == 0) {
      _inFlight.deliverNotice?.call(Tone.accent, '没有可恢复的购买。');
    } else {
      _inFlight.deliverToast?.call('购买已恢复。');
    }
  });

  Future<void> _openWebBilling([String fragment = '']) =>
      _run(_SubAction.web, () async {
        final cycle = _yearly ? 'yearly' : 'monthly';
        final url =
            '$keytaoWordPlatformUrl/billing?from=app&tier=$_tier&cycle=$cycle$fragment';
        c.markPendingWebBillingSync();
        if (!await c.open(url)) {
          throw StateError('无法打开系统浏览器，请手动访问 $url');
        }
        if (mounted) {
          setState(() => _waitingWebReturn = true);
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
    await _run(_SubAction.redeem, () async {
      final account = _account;
      try {
        await _direct.redeem(code);
      } catch (error) {
        if (mounted && account == _account) {
          setState(() => _codeError = errorText(error));
          _scrollTo(_redeemAnchor, end: true);
        }
        return;
      }
      if (!mounted || account != _account) return;
      _code.clear();
      setState(() {
        _redeemExpanded = false;
        _codeError = null;
      });
      showToast(context, '兑换成功。');
    });
  }

  Future<void> _refreshEntitlement() async {
    await c.refreshAiEntitlement();
    await _loadCatalog(force: true);
  }

  void _openLoginFromDialog(BuildContext context) {
    final navigator = Navigator.of(context);
    final hostContext = navigator.context;
    navigator.pop();
    unawaited(
      Future<void>.microtask(() {
        if (hostContext.mounted) {
          return showAccountDialog(hostContext, c);
        }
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
    return switch (reason) {
      AiSubscriptionEntryReason.trialExpired => (
        '你的 ${entitlement?.trialDays ?? 3} 天免费体验已结束',
        '选择方案，继续使用云端联想、纠错、润色与翻译。',
      ),
      AiSubscriptionEntryReason.trialExhausted => (
        '你的体验用量已用完',
        '选择方案，继续使用云端联想、纠错、润色与翻译。',
      ),
      AiSubscriptionEntryReason.dailyQuotaExceeded => (
        '今日 AI 用量已用完',
        '每日额度将于明日 00:00 重置。也可升级增加额度。',
      ),
      AiSubscriptionEntryReason.monthlyQuotaExceeded => (
        '本月 AI 用量已用完',
        '升级方案可增加每月额度。',
      ),
      _ when entitlement?.active == true && !entitlement!.trial => (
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
                busy: _busyAction == _SubAction.restore,
                onPress: _busy || signedOut ? null : _restore,
              ),
              AppButton(
                c.billingChannel == BillingChannel.appStore
                    ? '通过 App Store 购买'
                    : '通过 Google Play 购买',
                rank: mainRank,
                busy: _busyAction == _SubAction.buy,
                onPress:
                    _busy ||
                        signedOut ||
                        product == null ||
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
                busy: _busyAction == _SubAction.web,
                onPress: _busy ? null : () => _openWebBilling(),
              ),
            ];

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
                if (_notice case (final tone, final text))
                  NoticeBanner(tone: tone, title: text),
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
          // Mirrors `.acc-x` (top 20 right 18 on dialog, top 14 right 4 on
          // sheet), offset by the 1 px FloatingSurface border.
          Positioned(
            top: phoneSheet ? 13 : 19,
            right: phoneSheet ? 3 : 17,
            child: AppIconButton(
              AppIcons.x,
              label: '关闭',
              onPress: () => Navigator.of(context).pop(),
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
          busy: _busyAction == _SubAction.trial,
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
                      style: entitlement.active ? AppType.strong : muted,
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
                busy: _busyAction == _SubAction.trial,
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
          _waitingWebReturn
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
                      busy: _busyAction == _SubAction.redeem,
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
                final lead = Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: AppSpace.s12,
                  children: [
                    if (icon case final icon?) IconTile.icon(icon),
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
                    if (icon case final icon?) IconTile.icon(icon),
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
        '$knownPrice${store == null ? '/${widget.yearly ? '年' : '月'}' : ''}'
      else
        priceFallback,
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
              final priceWidget = Wrap(
                spacing: AppSpace.s4,
                runSpacing: AppSpace.s2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (knownPrice != null) ...[
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.baseline,
                      textBaseline: TextBaseline.alphabetic,
                      spacing: AppSpace.s4,
                      children: [
                        Text(
                          knownPrice,
                          style: AppType.pagePhone.merge(AppType.tabular),
                        ),
                        if (store == null)
                          Text(
                            '/${widget.yearly ? '年' : '月'}',
                            style: AppType.body.copyWith(color: palette.muted),
                          ),
                      ],
                    ),
                    if (saveLabel != null)
                      Text(
                        saveLabel,
                        style: AppType.caption.copyWith(color: palette.success),
                      ),
                  ] else
                    Text(
                      priceFallback,
                      style: AppType.body.copyWith(color: palette.muted),
                    ),
                ],
              );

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

              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: AppSpace.s4,
                children: [
                  if (widget.stacked)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      spacing: AppSpace.s12,
                      children: [
                        Expanded(child: nameWidget),
                        priceWidget,
                      ],
                    )
                  else ...[
                    nameWidget,
                    priceWidget,
                  ],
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
