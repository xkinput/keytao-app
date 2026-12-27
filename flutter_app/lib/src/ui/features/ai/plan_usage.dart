import 'dart:async' show unawaited;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import 'plan_billing_state.dart';

/// Persistent banner derived from [AppController.hasUnverifiedStoreOrders].
/// Shown in its own slot across the purchase window, AI page card, and 我的.
class AiUnverifiedPaymentBanner extends StatelessWidget {
  const AiUnverifiedPaymentBanner({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final flight = aiBillingFlightOf(controller);
    return ListenableBuilder(
      listenable: Listenable.merge([controller, flight]),
      builder: (context, _) {
        if (!controller.hasUnverifiedStoreOrders) {
          return const SizedBox.shrink();
        }
        final busy = flight.action != null || controller.claimingAiTrial;
        return NoticeBanner(
          tone: Tone.error,
          title: '已支付的订单尚未完成验证，请点击「恢复购买」同步额度。',
          actions: [
            AppButton(
              '恢复购买',
              busy: flight.action == AiBillingAction.restore,
              onPress: busy || flight.restoreInFlight
                  ? null
                  : () => unawaited(runAiStoreRestore(controller)),
            ),
          ],
        );
      },
    );
  }
}

/// Canonical plan tier ID (`lite`, `pro`, `max`) if the entitlement names one.
String? aiPlanTierId(AiEntitlementState? entitlement) {
  if (entitlement == null || !entitlement.active || entitlement.trial) {
    return null;
  }
  final raw = (entitlement.data['tier'] ?? entitlement.data['planName'] ?? '')
      .toString()
      .trim()
      .toLowerCase();
  if (raw == 'lite' || raw.endsWith(' lite')) return 'lite';
  if (raw == 'pro' || raw.endsWith(' pro')) return 'pro';
  if (raw == 'max' || raw.endsWith(' max')) return 'max';
  return null;
}

/// Unified display name for a plan tier.
String aiTierDisplayName(String tier, {String? fallback}) =>
    switch (tier.toLowerCase()) {
      'lite' => '轻享版 Lite',
      'pro' => '专业版 Pro',
      'max' => '旗舰版 Max',
      _ => fallback ?? tier,
    };

/// Unified display name for the current plan card and status headers.
String aiPlanDisplayName(AiEntitlementState? entitlement) =>
    switch (entitlement) {
      final state? when state.trial =>
        '试用中 · 剩 ${state.data['daysRemaining']} 天',
      final state? when state.unlimited =>
        '${state.data['planName'] ?? 'AI 会员'}',
      final state? when state.active => switch (aiPlanTierId(state)) {
        final tier? => aiTierDisplayName(tier),
        null => '${state.data['planName'] ?? 'AI 会员'}',
      },
      final state? when state.hasBonusQuota => '额度包',
      _ => '免费版',
    };

/// Status line used in the subscription dialog header and standalone usage.
String aiPlanStatusHeader(AiEntitlementState entitlement) {
  if (entitlement.active) {
    if (entitlement.trial) {
      return '试用中 · 剩余 ${entitlement.data['daysRemaining']} 天';
    }
    return '${aiPlanDisplayName(entitlement)} · 已订阅';
  }
  if (entitlement.hasBonusQuota) {
    if (entitlement.canClaimTrial) {
      return '可领取 ${entitlement.trialDays} 天免费试用（当前可直接使用单次额度包）';
    }
    if (entitlement.expired) {
      return '订阅已到期（当前可继续使用单次额度包）';
    }
  }
  if (entitlement.expired) return '订阅已到期';
  if (entitlement.canClaimTrial) {
    return '可领取 ${entitlement.trialDays} 天免费试用';
  }
  if (entitlement.hasUsedTrial) {
    return '当前账号尚未开通 AI 服务（已试用过 ${entitlement.trialDays} 天）';
  }
  return '当前账号尚未开通 AI 服务';
}

/// Expiry text (`yyyy/m/d 到期`) when an active, non-unlimited plan has one.
String? aiExpiryLabel(BuildContext context, AiEntitlementState? entitlement) {
  if (entitlement == null || !entitlement.active || entitlement.unlimited) {
    return null;
  }
  final expiry = DateTime.tryParse(
    entitlement.data['expiresAt'] as String? ?? '',
  );
  if (expiry == null) return null;
  return '${MaterialLocalizations.of(context).formatCompactDate(expiry.toLocal())} 到期';
}

/// Whether the entitlement should display the two quota meter boxes.
bool aiHasUsageMeters(AiEntitlementState? entitlement) =>
    entitlement != null &&
    !entitlement.unlimited &&
    (entitlement.active || entitlement.hasBonusHistory);

String aiFormatCount(BuildContext context, int value) =>
    MaterialLocalizations.of(context).formatDecimal(value);

/// Ghost button toggling the quota breakdown lines inside [AiUsageMeters].
class AiUsageDetailToggle extends StatelessWidget {
  const AiUsageDetailToggle({
    super.key,
    required this.expanded,
    required this.onToggle,
  });

  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => AppButton(
    expanded ? '收起明细' : '查看明细',
    key: const ValueKey('ai-quota-detail-toggle'),
    rank: ButtonRank.ghost,
    iconEnd: expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
    expanded: expanded,
    onPress: onToggle,
  );
}

/// Today and total AI quota meter grid (`.ai-meters`), shared by
/// [AiCurrentPlanCard], [AiUsageSummary], and the purchase dialog.
class AiUsageMeters extends StatelessWidget {
  const AiUsageMeters({
    super.key,
    required this.entitlement,
    required this.expanded,
    this.onHero = false,
  });

  final AiEntitlementState entitlement;
  final bool expanded;
  final bool onHero;

  @override
  Widget build(BuildContext context) {
    final hasPlan = entitlement.active;
    final hasBonus = entitlement.hasBonusQuota;
    final periodLabel = entitlement.trial ? '试用总量' : '本月计划';
    final reset = DateTime.tryParse(
      entitlement.usage['resetAt'] as String? ?? '',
    );
    final format = MaterialLocalizations.of(context);

    String? exhaustedHint({
      required String period,
      required String shortLabel,
      required bool isDaily,
      required int available,
      required int totalAvailable,
    }) {
      if (available > 0) return null;
      if (isDaily && hasPlan && reset != null && totalAvailable > 0) {
        final local = reset.toLocal();
        return '$period$shortLabel额度已用完，${format.formatCompactDate(local)} '
            '${format.formatTimeOfDay(TimeOfDay.fromDateTime(local))} 重置。';
      }
      if (isDaily && totalAvailable <= 0) {
        return null;
      }
      return '$period$shortLabel额度已用完，可查看升级选项。';
    }

    final todayBox = _MeterBox(
      title: '今日可用',
      subtitle: hasPlan && hasBonus ? '计划今日 + 单次包' : null,
      onHero: onHero,
      expanded: expanded,
      rows: [
        _MeterMetric(
          label: '云端联想',
          shortLabel: '联想',
          available: entitlement.todayAvailablePredict,
          planRemaining: entitlement.effectiveDailyPredictPlan,
          planLimit: hasPlan ? entitlement.dailyPredictLimit : 0,
          planLabel: '今日计划',
          bonusRemaining: entitlement.bonusPredict,
          bonusUsed: entitlement.bonusPredictUsed,
          semanticsLabel:
              '今日可用云端联想 ${aiFormatCount(context, entitlement.todayAvailablePredict)} 次',
          limitSemanticsLabel: hasPlan && entitlement.dailyPredictLimit > 0
              ? '今日联想剩余 ${entitlement.dailyPredictRemaining} / ${entitlement.dailyPredictLimit}'
              : null,
          exhaustedMessage: exhaustedHint(
            period: '今日',
            shortLabel: '联想',
            isDaily: true,
            available: entitlement.todayAvailablePredict,
            totalAvailable: entitlement.totalAvailablePredict,
          ),
        ),
        _MeterMetric(
          label: '润色与翻译',
          shortLabel: '润色',
          available: entitlement.todayAvailableTransform,
          planRemaining: entitlement.effectiveDailyTransformPlan,
          planLimit: hasPlan ? entitlement.dailyTransformLimit : 0,
          planLabel: '今日计划',
          bonusRemaining: entitlement.bonusTransform,
          bonusUsed: entitlement.bonusTransformUsed,
          semanticsLabel:
              '今日可用润色与翻译 ${aiFormatCount(context, entitlement.todayAvailableTransform)} 次',
          limitSemanticsLabel: hasPlan && entitlement.dailyTransformLimit > 0
              ? '今日润色剩余 ${entitlement.dailyTransformRemaining} / ${entitlement.dailyTransformLimit}'
              : null,
          exhaustedMessage: exhaustedHint(
            period: '今日',
            shortLabel: '润色',
            isDaily: true,
            available: entitlement.todayAvailableTransform,
            totalAvailable: entitlement.totalAvailableTransform,
          ),
        ),
      ],
    );

    final totalBox = _MeterBox(
      title: '总量剩余',
      subtitle: hasBonus
          ? (hasPlan ? '$periodLabel + 单次包' : '长期有效')
          : null,
      onHero: onHero,
      expanded: expanded,
      rows: [
        _MeterMetric(
          label: '云端联想',
          shortLabel: '联想',
          available: entitlement.totalAvailablePredict,
          planRemaining: hasPlan ? entitlement.monthlyPredictRemaining : 0,
          planLimit: hasPlan ? entitlement.monthlyPredictLimit : 0,
          planLabel: periodLabel,
          bonusRemaining: entitlement.bonusPredict,
          bonusUsed: entitlement.bonusPredictUsed,
          semanticsLabel:
              '总量剩余云端联想 ${aiFormatCount(context, entitlement.totalAvailablePredict)} 次',
          limitSemanticsLabel: hasPlan && entitlement.monthlyPredictLimit > 0
              ? '${entitlement.trial ? '试用总量' : '本月'}联想剩余 ${entitlement.monthlyPredictRemaining} / ${entitlement.monthlyPredictLimit}'
              : null,
          exhaustedMessage: exhaustedHint(
            period: entitlement.trial ? '试用总量' : '本月',
            shortLabel: '联想',
            isDaily: false,
            available: entitlement.totalAvailablePredict,
            totalAvailable: entitlement.totalAvailablePredict,
          ),
        ),
        _MeterMetric(
          label: '润色与翻译',
          shortLabel: '润色',
          available: entitlement.totalAvailableTransform,
          planRemaining: hasPlan ? entitlement.monthlyTransformRemaining : 0,
          planLimit: hasPlan ? entitlement.monthlyTransformLimit : 0,
          planLabel: periodLabel,
          bonusRemaining: entitlement.bonusTransform,
          bonusUsed: entitlement.bonusTransformUsed,
          semanticsLabel:
              '总量剩余润色与翻译 ${aiFormatCount(context, entitlement.totalAvailableTransform)} 次',
          limitSemanticsLabel: hasPlan && entitlement.monthlyTransformLimit > 0
              ? '${entitlement.trial ? '试用总量' : '本月'}润色剩余 ${entitlement.monthlyTransformRemaining} / ${entitlement.monthlyTransformLimit}'
              : null,
          exhaustedMessage: exhaustedHint(
            period: entitlement.trial ? '试用总量' : '本月',
            shortLabel: '润色',
            isDaily: false,
            available: entitlement.totalAvailableTransform,
            totalAvailable: entitlement.totalAvailableTransform,
          ),
        ),
      ],
    );

    final wide = WidthClass.of(context) >= WidthClass.medium;
    return LayoutBuilder(
      builder: (context, constraints) {
        final scaledNarrow =
            MediaQuery.textScalerOf(context).scale(14) > 18 &&
            constraints.maxWidth < 420;
        final twoColumns = !scaledNarrow && (!expanded || wide);
        if (!twoColumns) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [todayBox, totalBox],
          );
        }
        return IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              Expanded(child: todayBox),
              Expanded(child: totalBox),
            ],
          ),
        );
      },
    );
  }
}

class _MeterMetric {
  const _MeterMetric({
    required this.label,
    required this.shortLabel,
    required this.available,
    required this.planRemaining,
    required this.planLimit,
    required this.planLabel,
    required this.bonusRemaining,
    required this.bonusUsed,
    required this.semanticsLabel,
    required this.limitSemanticsLabel,
    required this.exhaustedMessage,
  });

  final String label;
  final String shortLabel;
  final int available;
  final int planRemaining;
  final int planLimit;
  final String planLabel;
  final int bonusRemaining;
  final int bonusUsed;
  final String semanticsLabel;
  final String? limitSemanticsLabel;
  final String? exhaustedMessage;

  double get ratio {
    final denominator =
        planLimit +
        (bonusUsed > 0 ? bonusRemaining + bonusUsed : bonusRemaining);
    if (denominator <= 0) return available > 0 ? 1.0 : 0.0;
    return (available / denominator).clamp(0.0, 1.0);
  }
}

class _MeterBox extends StatelessWidget {
  const _MeterBox({
    required this.title,
    this.subtitle,
    required this.onHero,
    required this.expanded,
    required this.rows,
  });

  final String title;
  final String? subtitle;
  final bool onHero;
  final bool expanded;
  final List<_MeterMetric> rows;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(AppSpace.s12),
      decoration: AppDecoration(
        color: onHero ? palette.fieldFill : palette.control,
        highlight: onHero ? palette.highlight : null,
        radius: AppRadius.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s12,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: AppSpace.s8,
            children: [
              Text(title, style: AppType.label.copyWith(color: palette.muted)),
              if (subtitle case final sub? when sub.isNotEmpty)
                Text(
                  sub,
                  style: AppType.caption.copyWith(color: palette.muted),
                ),
            ],
          ),
          for (final row in rows)
            _MeterRow(sectionTitle: title, metric: row, expanded: expanded),
        ],
      ),
    );
  }
}

class _MeterRow extends StatelessWidget {
  const _MeterRow({
    required this.sectionTitle,
    required this.metric,
    required this.expanded,
  });

  final String sectionTitle;
  final _MeterMetric metric;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final ratio = metric.ratio;
    final zero = metric.available == 0;
    final low = !zero && ratio <= 0.2;
    final countText = '${aiFormatCount(context, metric.available)} 次';
    final planUsed = (metric.planLimit - metric.planRemaining).clamp(
      0,
      metric.planLimit,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s4,
      children: [
        Semantics(
          container: true,
          label: metric.semanticsLabel,
          excludeSemantics: true,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: AppSpace.s8,
            children: [
              Flexible(
                child: Text(
                  metric.label,
                  style: AppType.body.copyWith(color: palette.ink),
                ),
              ),
              Text(
                countText,
                style: AppType.strong
                    .merge(AppType.tabular)
                    .copyWith(color: zero ? palette.error : palette.ink),
              ),
            ],
          ),
        ),
        Semantics(
          container: true,
          label: '$sectionTitle，${metric.label}',
          value: '${(ratio * 100).round()}%',
          child: ExcludeSemantics(
            child: SizedBox(
              height: 4,
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: ratio),
                duration: AppMotion.of(context, AppMotion.mid),
                curve: AppMotion.ease,
                builder: (_, value, _) {
                  final factor = zero ? 0.0 : value.clamp(0.0, 1.0);
                  return ClipRRect(
                    borderRadius: BorderRadius.circular(AppRadius.full),
                    child: DecoratedBox(
                      decoration: AppDecoration(
                        color: palette.track,
                        radius: AppRadius.full,
                      ),
                      child: factor > 0
                          ? Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: FractionallySizedBox(
                                widthFactor: factor,
                                heightFactor: 1,
                                child: DecoratedBox(
                                  decoration: low
                                      ? AppDecoration(
                                          color: palette.warning,
                                          radius: AppRadius.full,
                                        )
                                      : const AppDecoration(
                                          gradient: AppPalette.accentFill,
                                          radius: AppRadius.full,
                                        ),
                                ),
                              ),
                            )
                          : const SizedBox.expand(),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
        if (expanded) ...[
          if (metric.planLimit > 0)
            Semantics(
              container: true,
              label: metric.limitSemanticsLabel,
              child: Text(
                '${metric.planLabel} 剩 ${aiFormatCount(context, metric.planRemaining)} / '
                '${aiFormatCount(context, metric.planLimit)}（已用 ${aiFormatCount(context, planUsed)}）',
                style: AppType.caption
                    .merge(AppType.tabular)
                    .copyWith(color: palette.muted),
              ),
            ),
          if (metric.bonusRemaining > 0 || metric.bonusUsed > 0)
            Text(
              '单次包 剩 ${aiFormatCount(context, metric.bonusRemaining)}'
              '（已用 ${aiFormatCount(context, metric.bonusUsed)}）',
              style: AppType.caption
                  .merge(AppType.tabular)
                  .copyWith(color: palette.muted),
            ),
          if (metric.exhaustedMessage case final msg?)
            Text(msg, style: AppType.caption.copyWith(color: palette.error)),
        ],
      ],
    );
  }
}

/// Standalone AI usage summary widget. Kept for external callers.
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final c = widget.controller;
      final palette = AppPalette.of(context);
      final muted = AppType.body.copyWith(color: palette.muted);
      final entitlement = c.aiEntitlement;

      if (c.accountUser == null) {
        return Text('登录领取 3 天免费试用', style: muted);
      }
      if (entitlement == null) {
        if (c.aiEntitlementError case final error?) {
          return Row(
            spacing: AppSpace.s12,
            children: [
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    error,
                    style: AppType.body.copyWith(color: palette.error),
                  ),
                ),
              ),
              AppButton(
                '重试',
                icon: AppIcons.refresh,
                onPress: c.refreshAiEntitlement,
              ),
            ],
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
      if (entitlement.unlimited) {
        return Text('AI 服务已激活 · 不限额度', style: AppType.strong);
      }
      if (entitlement.canClaimTrial && !entitlement.hasBonusHistory) {
        return Text(
          '可领取 ${entitlement.trialDays} 天免费试用，含 '
          '${entitlement.data['trialPredictTotal']} 次联想和 '
          '${entitlement.data['trialTransformTotal']} 次润色与翻译。',
          style: muted,
        );
      }
      if (!aiHasUsageMeters(entitlement)) {
        return Text(aiPlanStatusHeader(entitlement), style: muted);
      }

      final expiryLabel = aiExpiryLabel(context, entitlement);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          if (!entitlement.active || widget.showStatusHeader)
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
                      if (expiryLabel != null)
                        Text(
                          expiryLabel,
                          style: muted.merge(AppType.tabular),
                        ),
                    ],
                  ),
                ),
                AiUsageDetailToggle(
                  expanded: _expanded,
                  onToggle: () => setState(() => _expanded = !_expanded),
                ),
              ],
            ),
          AiUsageMeters(entitlement: entitlement, expanded: _expanded),
          if (entitlement.active && !widget.showStatusHeader)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: AiUsageDetailToggle(
                expanded: _expanded,
                onToggle: () => setState(() => _expanded = !_expanded),
              ),
            ),
        ],
      );
    },
  );
}
