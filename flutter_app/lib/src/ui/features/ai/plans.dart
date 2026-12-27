import 'dart:async';

import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart' show keytaoWordPlatformUrl;
import '../../../billing/billing_service.dart'
    show DirectBillingService, StoreBillingService;
import '../../app_icons.dart';
import '../../login.dart';
import '../../widgets.dart';

Future<void>? _activeDialog;

Future<void> showAiSubscriptionDialog(
  BuildContext context,
  AppController controller, {
  AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
}) async {
  if (_activeDialog case final active?) return active;
  unawaited(controller.refreshAiEntitlement());
  final result = showFDialog<void>(
    context: context,
    useSafeArea: controller.isMobile,
    builder: (context, _, animation) =>
        AiSubscriptionDialog(controller: controller, entryReason: reason),
  );
  _activeDialog = result;
  try {
    await result;
  } finally {
    _activeDialog = null;
  }
}

class AiCurrentPlanCard extends StatelessWidget {
  const AiCurrentPlanCard({
    super.key,
    required this.controller,
    this.showUsage = false,
    this.showRefresh = false,
  });

  final AppController controller;
  final bool showUsage;
  final bool showRefresh;

  @override
  Widget build(BuildContext context) {
    final entitlement = controller.aiEntitlement;
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final muted = typography.sm.copyWith(color: colors.mutedForeground);
    final plan = switch (entitlement) {
      final state? when state.trial =>
        '试用中 · 剩 ${state.data['daysRemaining']} 天',
      final state? when state.active => switch ((state.data['tier'] ??
              state.data['planName'])
          .toString()
          .toLowerCase()) {
        'lite' => '轻享 Lite',
        'pro' => '专业 Pro',
        'max' => '旗舰 Max',
        _ => '${state.data['planName'] ?? 'AI 会员'}',
      },
      final state? when state.hasBonusQuota => '额度包',
      _ => '免费版',
    };
    final action =
        controller.accountUser == null || entitlement?.canClaimTrial == true
        ? '开启试用'
        : entitlement?.unlimited == true
        ? '查看'
        : entitlement?.active == true
        ? '升级'
        : showUsage
        ? '订阅'
        : '升级';
    final expiry = DateTime.tryParse(
      entitlement?.data['expiresAt'] as String? ?? '',
    );
    final expiryLabel =
        expiry != null && entitlement?.active == true && !entitlement!.unlimited
        ? '${MaterialLocalizations.of(context).formatCompactDate(expiry.toLocal())} 到期'
        : null;
    void open() => showAiSubscriptionDialog(context, controller);

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: EdgeInsets.all(controller.isMobile ? 14 : 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '当前计划',
                      style: muted.copyWith(fontWeight: FontWeight.w600),
                    ),
                    OutlinedButton(
                      onPressed: open,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: colors.primary,
                        backgroundColor: colors.primary.withValues(alpha: .08),
                        side: BorderSide(
                          color: colors.primary.withValues(alpha: .28),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        minimumSize: const Size(0, 30),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(plan),
                    ),
                    if (expiryLabel != null && showUsage)
                      Text(
                        expiryLabel,
                        style: typography.xs.copyWith(
                          color: colors.mutedForeground,
                        ),
                      ),
                  ],
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    if (showRefresh && controller.accountUser != null)
                      ActionButton(
                        '刷新额度',
                        icon: AppIcons.refresh,
                        iconOnly: true,
                        compact: true,
                        tooltip: '刷新额度',
                        onPress: controller.refreshAiEntitlement,
                      ),
                    ActionButton(
                      action,
                      primary: true,
                      compact: true,
                      onPress: open,
                    ),
                  ],
                ),
              ],
            ),
            if (showUsage) ...[
              Divider(height: 1, color: colors.border),
              AiUsageSummary(
                controller: controller,
                compact: true,
                showStatusHeader: false,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class AiUsageSummary extends StatefulWidget {
  const AiUsageSummary({
    super.key,
    required this.controller,
    this.compact = false,
    this.showStatusHeader = true,
  });
  final AppController controller;
  final bool compact;
  final bool showStatusHeader;

  @override
  State<AiUsageSummary> createState() => _AiUsageSummaryState();
}

class _AiUsageSummaryState extends State<AiUsageSummary> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final compact = widget.compact;
    final showStatusHeader = widget.showStatusHeader;
    final entitlement = controller.aiEntitlement;
    final palette = context.theme.colors;
    final typography = context.theme.typography.body;
    final muted = typography.sm.copyWith(color: palette.mutedForeground);
    if (controller.accountUser == null) {
      return Text('登录领取 3 天免费试用', style: muted);
    }
    if (entitlement == null) {
      final error = controller.aiEntitlementError;
      if (error != null) {
        return Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 6,
          children: [
            Text(error, style: typography.sm.copyWith(color: palette.error)),
            TextButton(
              onPressed: controller.refreshAiEntitlement,
              child: const Text('重试'),
            ),
          ],
        );
      }
      return Row(
        spacing: 8,
        children: [
          const SizedBox.square(
            dimension: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          Text('正在读取 AI 用量…', style: muted),
        ],
      );
    }
    if (entitlement.unlimited) {
      return Text(
        'AI 服务已激活 · 不限额度',
        style: typography.sm.copyWith(fontWeight: FontWeight.w500),
      );
    }
    if (entitlement.canClaimTrial && !entitlement.hasBonusHistory) {
      return Text(
        '可领取 ${entitlement.data['trialDays']} 天免费试用，含 '
        '${entitlement.data['trialPredictTotal']} 次联想和 '
        '${entitlement.data['trialTransformTotal']} 次润色与翻译。',
        style: muted,
      );
    }
    if (!entitlement.active && !entitlement.hasBonusHistory) {
      final statusMessage = entitlement.expired
          ? '订阅已到期'
          : entitlement.hasUsedTrial
          ? '当前账号尚未开通 AI 服务（已试用过 ${entitlement.trialDays} 天）'
          : '当前账号尚未开通 AI 服务';
      return Text(statusMessage, style: muted);
    }

    const tabular = [FontFeature.tabularFigures()];
    final usage = entitlement.usage;
    final periodLabel = entitlement.trial ? '试用总量' : '本月计划';
    final expiry = DateTime.tryParse(
      entitlement.data['expiresAt'] as String? ?? '',
    );
    final reset = DateTime.tryParse(usage['resetAt'] as String? ?? '');
    final format = MaterialLocalizations.of(context);
    final hasPlan = entitlement.active;
    final hasBonus = entitlement.hasBonusQuota;

    final todayPredict = entitlement.todayAvailablePredict;
    final todayTransform = entitlement.todayAvailableTransform;
    final totalPredict = entitlement.totalAvailablePredict;
    final totalTransform = entitlement.totalAvailableTransform;

    Widget metricColumn(String label, int value, {String? semanticsLabel}) =>
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 2,
            children: [
              Text(
                label,
                style: typography.xs.copyWith(color: palette.mutedForeground),
              ),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Text(
                      '$value',
                      semanticsLabel: semanticsLabel,
                      style: typography.lg.copyWith(
                        fontFeatures: tabular,
                        fontWeight: FontWeight.w700,
                        color: value == 0 ? palette.error : palette.foreground,
                      ),
                    ),
                    const SizedBox(width: 2),
                    Text(
                      '次',
                      style: typography.xs.copyWith(
                        color: palette.mutedForeground,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );

    Widget summaryTile({
      required String title,
      required String subtitle,
      required int predict,
      required int transform,
    }) => DecoratedBox(
      decoration: BoxDecoration(
        color: palette.background,
        border: Border.all(color: palette.border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: EdgeInsets.all(compact ? 11 : 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 6,
              runSpacing: 2,
              children: [
                Text(
                  title,
                  style: typography.xs.copyWith(
                    color: palette.mutedForeground,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  subtitle,
                  style: typography.xs.copyWith(
                    color: palette.mutedForeground,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
            Row(
              children: [
                metricColumn(
                  '云端联想',
                  predict,
                  semanticsLabel: '$title云端联想 $predict 次',
                ),
                const SizedBox(width: 12),
                metricColumn(
                  '润色与翻译',
                  transform,
                  semanticsLabel: '$title润色与翻译 $transform 次',
                ),
              ],
            ),
          ],
        ),
      ),
    );

    Widget detailRow({
      required String label,
      required int totalAvailable,
      required int planRemaining,
      required int planLimit,
      required String planLabel,
      required int bonusRemaining,
      required int bonusUsed,
      String? semanticsLabel,
      String? exhaustedMessage,
    }) {
      final denominator =
          planLimit +
          (bonusUsed > 0 ? bonusRemaining + bonusUsed : bonusRemaining);
      final ratio = denominator > 0
          ? (totalAvailable / denominator).clamp(0.0, 1.0)
          : 0.0;
      final barColor = totalAvailable == 0
          ? palette.error
          : ratio <= 0.2
          ? const Color(0xFFD97706)
          : palette.primary;
      final parts = <String>[];
      if (planLimit > 0) {
        final planUsed = (planLimit - planRemaining).clamp(0, planLimit);
        parts.add(
          '$planLabel 剩 $planRemaining / $planLimit'
          '${planUsed > 0 ? '（已用 $planUsed）' : ''}',
        );
      }
      if (bonusRemaining > 0 || bonusUsed > 0) {
        parts.add(
          bonusUsed > 0
              ? '单次包 剩 $bonusRemaining（已用 $bonusUsed）'
              : '单次包 剩 $bonusRemaining',
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5,
        children: [
          Row(
            children: [
              Text(label, style: muted),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '$totalAvailable 次',
                  textAlign: TextAlign.end,
                  semanticsLabel: semanticsLabel,
                  style: typography.sm.copyWith(
                    fontFeatures: tabular,
                    fontWeight: FontWeight.w600,
                    color: totalAvailable == 0
                        ? palette.error
                        : palette.foreground,
                  ),
                ),
              ),
            ],
          ),
          LinearProgressIndicator(
            minHeight: 5,
            borderRadius: BorderRadius.circular(5),
            color: barColor,
            backgroundColor: palette.border,
            value: ratio,
          ),
          if (parts.isNotEmpty)
            Text(
              parts.join('  +  '),
              style: typography.xs.copyWith(
                fontFeatures: tabular,
                color: palette.mutedForeground,
              ),
            ),
          if (exhaustedMessage != null)
            Text(
              exhaustedMessage,
              style: typography.xs.copyWith(color: palette.error),
            ),
        ],
      );
    }

    String? exhaustedHint(
      String period,
      String label,
      bool isDaily,
      int avail,
    ) {
      if (avail > 0) return null;
      if (isDaily && hasPlan && reset != null) {
        return '$period$label额度已用完，${format.formatCompactDate(reset.toLocal())} '
            '${format.formatTimeOfDay(TimeOfDay.fromDateTime(reset.toLocal()))} 重置。';
      }
      return '$period$label额度已用完，可查看升级选项。';
    }

    Widget detailCard(String heading, List<Widget> rows) => DecoratedBox(
      decoration: BoxDecoration(
        color: palette.background,
        border: Border.all(color: palette.border),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: EdgeInsets.all(compact ? 11 : 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Text(
              heading,
              style: typography.xs.copyWith(
                color: palette.mutedForeground,
                fontWeight: FontWeight.w600,
              ),
            ),
            ...rows,
          ],
        ),
      ),
    );

    final statusHeader = hasPlan
        ? Text(
            entitlement.trial
                ? '试用中 · 剩余 ${entitlement.data['daysRemaining']} 天'
                : '${entitlement.data['planName'] ?? 'AI 会员'} · 已订阅',
            style: typography.md.copyWith(
              fontWeight: compact ? FontWeight.w600 : FontWeight.w700,
            ),
          )
        : Text(
            entitlement.canClaimTrial
                ? '可领取 ${entitlement.data['trialDays']} 天免费试用（当前可直接使用单次额度包）'
                : entitlement.expired
                ? '订阅已到期（当前可继续使用单次额度包）'
                : entitlement.hasUsedTrial
                ? '当前账号尚未开通 AI 服务（已试用过 ${entitlement.trialDays} 天）'
                : '当前账号尚未开通 AI 服务',
            style: muted,
          );
    final expiryLabel = hasPlan && expiry != null
        ? '${format.formatCompactDate(expiry.toLocal())} 到期'
        : null;

    final todayTile = summaryTile(
      title: '今日可用',
      subtitle: hasPlan && hasBonus
          ? '计划今日 + 单次包'
          : hasPlan
          ? '今日计划剩余'
          : '单次包可用',
      predict: todayPredict,
      transform: todayTransform,
    );
    final totalTile = summaryTile(
      title: '总量剩余',
      subtitle: hasPlan && hasBonus
          ? '$periodLabel + 单次包'
          : hasPlan
          ? '$periodLabel剩余'
          : '长期有效',
      predict: totalPredict,
      transform: totalTransform,
    );

    final dailyDetailCard = detailCard('今日可用明细', [
      detailRow(
        label: '云端联想',
        totalAvailable: todayPredict,
        planRemaining: entitlement.effectiveDailyPredictPlan,
        planLimit: hasPlan ? entitlement.dailyPredictLimit : 0,
        planLabel: '今日计划',
        bonusRemaining: entitlement.bonusPredict,
        bonusUsed: entitlement.bonusPredictUsed,
        semanticsLabel: hasPlan
            ? '今日联想剩余 ${entitlement.dailyPredictRemaining} / ${entitlement.dailyPredictLimit}'
            : null,
        exhaustedMessage: exhaustedHint('今日', '联想', true, todayPredict),
      ),
      detailRow(
        label: '润色与翻译',
        totalAvailable: todayTransform,
        planRemaining: entitlement.effectiveDailyTransformPlan,
        planLimit: hasPlan ? entitlement.dailyTransformLimit : 0,
        planLabel: '今日计划',
        bonusRemaining: entitlement.bonusTransform,
        bonusUsed: entitlement.bonusTransformUsed,
        semanticsLabel: hasPlan
            ? '今日润色剩余 ${entitlement.dailyTransformRemaining} / ${entitlement.dailyTransformLimit}'
            : null,
        exhaustedMessage: exhaustedHint('今日', '润色', true, todayTransform),
      ),
    ]);

    final totalDetailCard = detailCard('总量剩余明细', [
      detailRow(
        label: '云端联想',
        totalAvailable: totalPredict,
        planRemaining: hasPlan ? entitlement.monthlyPredictRemaining : 0,
        planLimit: hasPlan ? entitlement.monthlyPredictLimit : 0,
        planLabel: periodLabel,
        bonusRemaining: entitlement.bonusPredict,
        bonusUsed: entitlement.bonusPredictUsed,
        semanticsLabel: hasPlan
            ? '${entitlement.trial ? '试用总量' : '本月'}联想剩余 ${entitlement.monthlyPredictRemaining} / ${entitlement.monthlyPredictLimit}'
            : null,
        exhaustedMessage: exhaustedHint(
          entitlement.trial ? '试用总量' : '本月',
          '联想',
          false,
          totalPredict,
        ),
      ),
      detailRow(
        label: '润色与翻译',
        totalAvailable: totalTransform,
        planRemaining: hasPlan ? entitlement.monthlyTransformRemaining : 0,
        planLimit: hasPlan ? entitlement.monthlyTransformLimit : 0,
        planLabel: periodLabel,
        bonusRemaining: entitlement.bonusTransform,
        bonusUsed: entitlement.bonusTransformUsed,
        semanticsLabel: hasPlan
            ? '${entitlement.trial ? '试用总量' : '本月'}润色剩余 ${entitlement.monthlyTransformRemaining} / ${entitlement.monthlyTransformLimit}'
            : null,
        exhaustedMessage: exhaustedHint(
          entitlement.trial ? '试用总量' : '本月',
          '润色',
          false,
          totalTransform,
        ),
      ),
    ]);

    Widget twoColumn(Widget first, Widget second) => LayoutBuilder(
      builder: (context, constraints) {
        const gap = 10.0;
        final width = constraints.maxWidth;
        if (width >= 420) {
          final itemWidth = (width - gap) / 2;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: itemWidth, child: first),
              const SizedBox(width: gap),
              SizedBox(width: itemWidth, child: second),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: gap,
          children: [first, second],
        );
      },
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        if (!hasPlan || showStatusHeader)
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 4,
            children: [
              statusHeader,
              if (expiryLabel != null) Text(expiryLabel, style: muted),
            ],
          ),
        twoColumn(todayTile, totalTile),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            key: const ValueKey('ai-quota-detail-toggle'),
            onPressed: () => setState(() => _expanded = !_expanded),
            style: TextButton.styleFrom(
              foregroundColor: palette.mutedForeground,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              minimumSize: const Size(0, 28),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: Icon(
              _expanded ? Icons.expand_less : Icons.expand_more,
              size: 16,
            ),
            iconAlignment: IconAlignment.end,
            label: Text(
              _expanded ? '收起明细' : '查看明细',
              style: typography.xs.copyWith(fontWeight: FontWeight.w500),
            ),
          ),
        ),
        if (_expanded) twoColumn(dailyDetailCard, totalDetailCard),
      ],
    );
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
  final _redeemFocus = FocusNode();
  bool _yearly = false;
  bool _busy = false;
  bool _redeemExpanded = false;
  String _tier = 'pro';
  String? _notice;
  Object? _account;
  String? _catalogKey;
  bool _loadingCatalog = false;
  Map<String, String> _prices = {};

  AppController get c => widget.controller;
  StoreBillingService? get _store => switch (c.billingService) {
    final StoreBillingService service => service,
    _ => null,
  };
  DirectBillingService get _direct => c.billingService as DirectBillingService;

  @override
  void initState() {
    super.initState();
    _account = c.accountUser?.id;
    c.addListener(_accountChanged);
    _loadCatalog();
  }

  Future<void> _loadCatalog({bool force = false}) async {
    final store = _store;
    if (store == null) return;
    final ids =
        (c.aiEntitlement?.plans ?? [])
            .map((p) => p[store.productKey])
            .whereType<String>()
            .toSet()
            .toList()
          ..sort();
    final key = ids.join(',');
    if (!force && _catalogKey == key) return;
    _catalogKey = key;
    _prices = {};
    if (mounted) {
      setState(() => _loadingCatalog = ids.isNotEmpty);
    } else {
      _loadingCatalog = ids.isNotEmpty;
    }
    try {
      final prices = await store.loadProducts(ids);
      if (mounted && _catalogKey == key) {
        setState(() {
          _prices = prices;
          _loadingCatalog = false;
        });
      }
    } catch (error) {
      if (mounted && _catalogKey == key) {
        setState(() {
          _loadingCatalog = false;
          _notice = errorText(error);
        });
      }
    }
  }

  Future<void> _storePurchase(String product) async {
    final result = await _store!.purchase(product);
    if (!mounted) return;
    setState(
      () => _notice = switch (result['status']) {
        'purchased' => '订阅已同步。',
        'pending' => '购买等待确认。',
        'cancelled' => '购买已取消。',
        _ => '应用商店购买失败，请重试。',
      },
    );
  }

  Future<void> _restore() async {
    final count = await _store!.restorePurchases();
    if (mounted) setState(() => _notice = count == 0 ? '没有可恢复的购买。' : '购买已恢复。');
  }

  void _accountChanged() {
    _loadCatalog();
    final current = c.accountUser?.id;
    if (_account == current) return;
    _account = current;
    _code.clear();
    setState(() => _notice = null);
  }

  @override
  void dispose() {
    c.removeListener(_accountChanged);
    _code.dispose();
    _redeemFocus.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) setState(() => _notice = errorText(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openWebBilling([String fragment = '']) => _run(() async {
    final cycle = _yearly ? 'yearly' : 'monthly';
    final url =
        '$keytaoWordPlatformUrl/billing?from=app&tier=$_tier&cycle=$cycle$fragment';
    c.markPendingWebBillingSync();
    if (!await c.open(url)) {
      throw StateError('无法打开系统浏览器，请手动访问 $url');
    }
  });

  Future<void> _redeemCode() => _run(() async {
    final code = _code.text.trim();
    if (code.isEmpty) throw StateError('请输入兑换码。');
    final account = _account;
    await _direct.redeem(code);
    if (!mounted || account != _account) return;
    _code.clear();
    setState(() => _notice = '兑换成功。');
  });

  Widget _planCard(
    BuildContext context,
    String tier,
    Map<String, dynamic> plan, {
    required bool stacked,
  }) {
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final numbers = MaterialLocalizations.of(context);
    final selected = tier == _tier;
    final name = switch (tier) {
      'lite' => '轻享版 Lite',
      'max' => '旗舰版 Max',
      _ => '专业版 Pro',
    };
    final amount = plan['priceFen'] as int?;
    final price = amount == null
        ? '—'
        : (amount / 100).toStringAsFixed(amount % 100 == 0 ? 0 : 2);
    final store = _store;
    final storePrice = store == null ? null : _prices[plan[store.productKey]];
    final dark = colors.brightness == Brightness.dark;
    final muted = typography.sm.copyWith(color: colors.mutedForeground);
    final selectedFill = Color.alphaBlend(
      colors.primary.withValues(alpha: dark ? .14 : .055),
      colors.card,
    );
    final nameLabel = Wrap(
      spacing: 6,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(name, style: typography.md.copyWith(fontWeight: FontWeight.w600)),
        if (tier == 'pro')
          DecoratedBox(
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: dark ? .22 : .12),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              child: Text(
                '推荐',
                style: typography.xs.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: colors.primary,
                ),
              ),
            ),
          ),
      ],
    );
    final storeFallback = _loadingCatalog ? '获取价格中…' : '暂不可用';
    final priceLabel = Text.rich(
      TextSpan(
        text: store == null ? '¥$price' : storePrice ?? storeFallback,
        children: [
          if (store == null)
            TextSpan(text: '/${_yearly ? '年' : '月'}', style: muted),
        ],
      ),
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      textAlign: stacked ? TextAlign.end : TextAlign.start,
      style: store != null && storePrice == null
          ? typography.xs.copyWith(color: colors.mutedForeground)
          : typography.lg.copyWith(
              fontSize: stacked ? 20 : 28,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
    );
    String quota(Object? value) =>
        value is int ? numbers.formatDecimal(value) : '${value ?? '—'}';

    return Semantics(
      selected: selected,
      child: OutlinedButton(
        style: OutlinedButton.styleFrom(
          foregroundColor: colors.foreground,
          alignment: Alignment.topLeft,
          side: BorderSide(
            color: selected ? colors.primary : colors.border,
            width: selected ? 1.5 : 1,
          ),
          backgroundColor: selected ? selectedFill : colors.card,
          padding: EdgeInsets.symmetric(
            horizontal: stacked ? 14 : 16,
            vertical: stacked ? 11 : 14,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
        ),
        onPressed: _busy ? null : () => setState(() => _tier = tier),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: stacked ? 4 : 7,
          children: [
            if (stacked)
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(child: nameLabel),
                  const SizedBox(width: 8),
                  priceLabel,
                ],
              )
            else ...[
              nameLabel,
              priceLabel,
              const SizedBox(height: 1),
            ],
            for (final (label, daily, monthly) in [
              ('联想', 'dailyPredictLimit', 'monthlyPredictLimit'),
              ('润色', 'dailyTransformLimit', 'monthlyTransformLimit'),
            ])
              Text(
                '$label  ${quota(plan[daily])} 次/日  ·  ${quota(plan[monthly])} 次/月',
                style: muted,
              ),
          ],
        ),
      ),
    );
  }

  static const _comparison = [
    ('lite', 600, 4900, 300, 6000, 20, 300),
    ('pro', 1200, 9900, 1200, 25000, 80, 1200),
    ('max', 2500, 19900, 3500, 80000, 250, 4000),
  ];

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final entitlement = c.aiEntitlement;
      final reason = switch (widget.entryReason) {
        AiSubscriptionEntryReason.general ||
        AiSubscriptionEntryReason.subscriptionRequired =>
          entitlement?.exhaustionReason ?? widget.entryReason,
        final reason => reason,
      };
      final (title, subtitle) = switch (reason) {
        AiSubscriptionEntryReason.trialExhausted ||
        AiSubscriptionEntryReason.trialExpired => (
          reason == AiSubscriptionEntryReason.trialExpired
              ? '你的 3 天免费体验已结束'
              : '你的体验用量已用完',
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
      final cycle = _yearly ? 'yearly' : 'monthly';
      final plans = {
        for (final plan in entitlement?.plans ?? const <Map<String, dynamic>>[])
          if (plan['billingCycle'] == cycle) plan['tier'] as String: plan,
      };
      final colors = context.theme.colors;
      final typography = context.theme.typography.body;
      final muted = typography.sm.copyWith(color: colors.mutedForeground);
      final mobile = c.isMobile;
      final store = _store;
      final channels = store == null ? entitlement?.channels : null;
      final product = store == null
          ? null
          : plans[_tier]?[store.productKey] as String?;
      return Dialog(
        backgroundColor: colors.background,
        insetPadding: EdgeInsets.symmetric(
          horizontal: mobile ? 8 : 20,
          vertical: mobile ? 8 : 20,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(mobile ? 14 : 12),
          side: BorderSide(color: colors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 900),
          child: SingleChildScrollView(
            padding: EdgeInsets.all(mobile ? 14 : 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: mobile ? 12 : 16,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 5,
                        children: [
                          Text(
                            title,
                            style: typography.xl.copyWith(
                              fontSize: mobile ? 21 : 24,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(subtitle, style: muted),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      color: colors.foreground,
                      style: IconButton.styleFrom(
                        minimumSize: Size.square(mobile ? 44 : 36),
                      ),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.card,
                    border: Border.all(color: colors.border),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Padding(
                    padding: EdgeInsets.all(mobile ? 12 : 16),
                    child: AiUsageSummary(controller: c, compact: true),
                  ),
                ),
                if (c.accountUser == null)
                  ActionButton(
                    '登录领取 3 天免费试用',
                    primary: true,
                    onPress: c.bridgeReady
                        ? () => showAccountDialog(context, c)
                        : null,
                  )
                else if (entitlement?.canClaimTrial == true)
                  ActionButton(
                    '免费开启 ${entitlement!.data['trialDays']} 天试用（'
                    '${entitlement.data['trialPredictTotal']} 次联想 + '
                    '${entitlement.data['trialTransformTotal']} 次润色）',
                    primary: true,
                    onPress: _busy ? null : () => _run(c.claimAiTrial),
                  )
                else if (c.aiEntitlementError != null)
                  TextButton(
                    onPressed: c.refreshAiEntitlement,
                    child: const Text('刷新用量'),
                  ),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 6,
                  children: [
                    Text(
                      '额度方案',
                      style: typography.md.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 10,
                      runSpacing: 6,
                      children: [
                        SegmentedButton<bool>(
                          style: SegmentedButton.styleFrom(
                            foregroundColor: colors.mutedForeground,
                            selectedForegroundColor: colors.foreground,
                            selectedBackgroundColor: colors.secondary,
                            side: BorderSide(color: colors.border),
                            minimumSize: Size(0, mobile ? 44 : 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          showSelectedIcon: false,
                          segments: [
                            const ButtonSegment(
                              value: false,
                              label: Text('月付'),
                            ),
                            ButtonSegment(
                              value: true,
                              label: Text(store == null ? '年付省 32%' : '年付'),
                            ),
                          ],
                          selected: {_yearly},
                          onSelectionChanged: _busy
                              ? null
                              : (values) =>
                                    setState(() => _yearly = values.single),
                        ),
                      ],
                    ),
                  ],
                ),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final stacked = mobile || constraints.maxWidth < 650;
                    final cards = [
                      for (final (tier, monthly, yearly, dp, mp, dt, mt)
                          in _comparison)
                        if (entitlement == null || plans.containsKey(tier))
                          _planCard(
                            context,
                            tier,
                            plans[tier] ??
                                {
                                  'priceFen': _yearly ? yearly : monthly,
                                  'dailyPredictLimit': dp,
                                  'monthlyPredictLimit': mp,
                                  'dailyTransformLimit': dt,
                                  'monthlyTransformLimit': mt,
                                },
                            stacked: stacked,
                          ),
                    ];
                    return stacked
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8,
                            children: cards,
                          )
                        : IntrinsicHeight(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 12,
                              children: [
                                for (final card in cards) Expanded(child: card),
                              ],
                            ),
                          );
                  },
                ),
                if (store != null) ...[
                  FilledButton(
                    onPressed:
                        _busy ||
                            product == null ||
                            !_prices.containsKey(product) ||
                            c.accountUser == null
                        ? null
                        : () => _run(() => _storePurchase(product)),
                    child: Text(
                      c.billingChannel == BillingChannel.appStore
                          ? '通过 App Store 购买'
                          : '通过 Google Play 购买',
                    ),
                  ),
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    runSpacing: 4,
                    children: [
                      Text('一次性购买，不自动续费；用量或周期用完即停，按需再买。', style: muted),
                      Wrap(
                        spacing: 4,
                        children: [
                          if (!_loadingCatalog &&
                              product != null &&
                              !_prices.containsKey(product))
                            TextButton(
                              style: TextButton.styleFrom(
                                foregroundColor: colors.primary,
                              ),
                              onPressed: _busy
                                  ? null
                                  : () => _loadCatalog(force: true),
                              child: const Text('刷新价格'),
                            ),
                          TextButton(
                            style: TextButton.styleFrom(
                              foregroundColor: colors.foreground,
                            ),
                            onPressed: _busy || c.accountUser == null
                                ? null
                                : () => _run(_restore),
                            child: const Text('恢复购买'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ] else
                  ..._webManagedActions(
                    context,
                    canRedeem:
                        channels == null || channels['redeemCode'] == true,
                  ),
                if (_notice case final notice?)
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.secondary,
                      border: Border.all(color: colors.border),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      child: Text(
                        notice,
                        style: typography.sm.copyWith(color: colors.foreground),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );

  List<Widget> _webManagedActions(
    BuildContext context, {
    required bool canRedeem,
  }) {
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final muted = typography.xs.copyWith(color: colors.mutedForeground);
    final quiet = TextButton.styleFrom(foregroundColor: colors.foreground);
    final secondary = OutlinedButton.styleFrom(
      foregroundColor: colors.foreground,
      side: BorderSide(color: colors.border),
    );
    return [
      Divider(height: 1, color: colors.border),
      Text(
        '一次性购买，不自动续费；用量或周期用完即停，按需再买。将通过系统浏览器打开 KeyTao 网页端完成购买或查单；完成后点击网页「返回 KeyTao App」或切回本应用即可自动同步额度。',
        style: muted,
      ),
      Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10,
        runSpacing: 8,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              FilledButton(
                onPressed: _busy ? null : () => _openWebBilling(),
                child: const Text('前往网页升级与管理'),
              ),
              OutlinedButton(
                style: secondary,
                onPressed: _busy ? null : () => _openWebBilling('#orders'),
                child: const Text('查看我的订单'),
              ),
            ],
          ),
          if (canRedeem)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_redeemExpanded) ...[
                  SizedBox(
                    width: 216,
                    child: TextField(
                      controller: _code,
                      focusNode: _redeemFocus,
                      decoration: InputDecoration(
                        labelText: '兑换码',
                        border: const OutlineInputBorder(),
                        enabledBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: colors.border),
                        ),
                      ),
                      onSubmitted: (_) => _redeemCode(),
                    ),
                  ),
                  TextButton(
                    style: quiet,
                    onPressed: _busy ? null : _redeemCode,
                    child: const Text('确认兑换'),
                  ),
                ],
                TextButton(
                  key: const ValueKey('redeem-toggle'),
                  style: quiet,
                  onPressed: () {
                    setState(() => _redeemExpanded = !_redeemExpanded);
                    if (_redeemExpanded) _redeemFocus.requestFocus();
                  },
                  child: Text(_redeemExpanded ? '收起兑换码' : '兑换码激活'),
                ),
              ],
            ),
        ],
      ),
    ];
  }
}
