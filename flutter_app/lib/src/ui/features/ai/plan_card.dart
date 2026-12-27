import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../account/login.dart';
import 'plan_usage.dart';
import 'purchase_dialog.dart';

/// Current AI plan card: hero card on the AI page, plain section inside 我的.
class AiCurrentPlanCard extends StatefulWidget {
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
  State<AiCurrentPlanCard> createState() => _AiCurrentPlanCardState();
}

class _AiCurrentPlanCardState extends State<AiCurrentPlanCard> {
  bool _expanded = false;
  bool _refreshing = false;
  bool _claiming = false;
  String? _claimError;

  AppController get c => widget.controller;

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _claimError = null;
    });
    try {
      await c.refreshAiEntitlement();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _claimTrial() async {
    if (_claiming) return;
    final account = c.accountUser?.id;
    setState(() {
      _claiming = true;
      _claimError = null;
    });
    try {
      await c.claimAiTrial();
    } catch (error) {
      if (mounted && account == c.accountUser?.id) {
        setState(() => _claimError = errorText(error));
      }
    } finally {
      if (mounted) setState(() => _claiming = false);
    }
  }

  void _openLogin(BuildContext context) {
    final inPopup = ModalRoute.of(context) is PopupRoute;
    final host = inPopup ? Navigator.of(context).context : context;
    if (inPopup) {
      Navigator.of(context).popUntil((route) => route is! PopupRoute);
    }
    unawaited(showAccountDialog(host, c));
  }

  void _openSubscription(
    BuildContext context, {
    AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
  }) {
    unawaited(showAiSubscriptionDialog(context, c, reason: reason));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (context, _) {
      final hero =
          widget.showRefresh ||
          context.findAncestorWidgetOfExactType<DialogPane>() == null;
      final signedIn = c.accountUser != null;
      final entitlement = c.aiEntitlement;
      final entitlementError = c.aiEntitlementError;
      final loading =
          (signedIn && entitlement == null && entitlementError == null) ||
          (_claiming && hero);
      final failed =
          signedIn && entitlement == null && entitlementError != null;
      final notice = c.aiQuotaNotice;
      final hasMeters = widget.showUsage && aiHasUsageMeters(entitlement);

      return LayoutBuilder(
        builder: (context, constraints) {
          final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
          final inlineNotice =
              !loading &&
              !failed &&
              notice != null &&
              constraints.maxWidth / scale >= 310;
          final stackedNotice =
              !loading && !failed && notice != null && !inlineNotice;

          final trailing = <Widget>[
            if (inlineNotice) StatusDot(notice.title, tone: Tone.warning),
            if (hero && widget.showRefresh && signedIn && !loading && !failed)
              AppIconButton(
                AppIcons.refresh,
                label: '刷新额度',
                busy: _refreshing,
                onPress: _refresh,
              ),
          ];

          if (loading) {
            final body = Builder(
              builder: (context) {
                final palette = AppPalette.of(context);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s12,
                  children: [
                    Semantics(
                      liveRegion: true,
                      child: Row(
                        spacing: AppSpace.s8,
                        children: [
                          Spinner(
                            size: AppIconSize.normal,
                            color: palette.muted,
                          ),
                          const Expanded(child: Text('正在读取 AI 用量…')),
                        ],
                      ),
                    ),
                    const Skeleton(lines: 2, label: '正在读取 AI 用量…'),
                  ],
                );
              },
            );
            return hero
                ? AppCard(
                    look: CardLook.hero,
                    title: '当前计划',
                    trailing: trailing,
                    children: [body],
                  )
                : PageSection(title: '当前计划', children: [body]);
          }

          if (failed) {
            final body = Builder(
              builder: (context) {
                final palette = AppPalette.of(context);
                return _LeadRow(
                  lead: Semantics(
                    liveRegion: true,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: AppSpace.s8,
                      children: [
                        Icon(
                          AppIcons.alertCircle,
                          size: AppIconSize.normal,
                          color: palette.muted,
                        ),
                        Expanded(child: Text(entitlementError)),
                      ],
                    ),
                  ),
                  action: AppButton(
                    '重试',
                    icon: AppIcons.refresh,
                    busy: _refreshing,
                    onPress: _refresh,
                  ),
                );
              },
            );
            return hero
                ? AppCard(
                    look: CardLook.hero,
                    title: '当前计划',
                    children: [body],
                  )
                : PageSection(title: '当前计划', children: [body]);
          }

          final canDirectClaim =
              signedIn &&
              entitlement != null &&
              entitlement.canClaimTrial &&
              !entitlement.hasBonusHistory;
          final calm =
              signedIn &&
              entitlement != null &&
              (entitlement.unlimited ||
                  (hasMeters &&
                      notice == null &&
                      entitlement.canUsePredict &&
                      entitlement.canUseTransform));

          final ctaLabel = !signedIn || canDirectClaim
              ? '开启试用'
              : entitlement!.unlimited
              ? '查看'
              : notice != null && !hasMeters
              ? '继续订阅使用'
              : notice != null || !entitlement.canUseTransform
              ? '升级额度'
              : entitlement.active
              ? '升级'
              : '订阅';

          final VoidCallback? ctaPress = !signedIn
              ? (c.bridgeReady ? () => _openLogin(context) : null)
              : canDirectClaim
              ? _claimTrial
              : () => _openSubscription(
                  context,
                  reason: notice?.reason ?? AiSubscriptionEntryReason.general,
                );

          final cta = AppButton(
            ctaLabel,
            rank: calm ? ButtonRank.secondary : ButtonRank.primary,
            busy: _claiming && !hero,
            onPress: ctaPress,
          );

          final leadWidget = Builder(
            builder: (context) => _PlanLead(
              signedIn: signedIn,
              entitlement: entitlement,
              notice: notice,
            ),
          );

          if (!hasMeters) {
            final content = <Widget>[
              if (stackedNotice) StatusDot(notice.title, tone: Tone.warning),
              _LeadRow(lead: leadWidget, action: cta),
              if (_claimError case final err?)
                NoticeBanner(tone: Tone.error, title: err),
            ];
            return hero
                ? AppCard(
                    look: CardLook.hero,
                    title: '当前计划',
                    trailing: trailing,
                    children: content,
                  )
                : PageSection(
                    title: '当前计划',
                    trailing: trailing,
                    children: content,
                  );
          }

          final actions = <Widget>[
            cta,
            AiUsageDetailToggle(
              expanded: _expanded,
              onToggle: () => setState(() => _expanded = !_expanded),
            ),
          ];
          final meters = Builder(
            builder: (context) => AiUsageMeters(
              entitlement: entitlement!,
              expanded: _expanded,
              onHero: hero,
            ),
          );

          return hero
              ? AppCard(
                  look: CardLook.hero,
                  title: '当前计划',
                  trailing: trailing,
                  actions: actions,
                  children: [
                    if (stackedNotice)
                      StatusDot(notice.title, tone: Tone.warning),
                    leadWidget,
                    meters,
                    if (_claimError case final err?)
                      NoticeBanner(tone: Tone.error, title: err),
                  ],
                )
              : PageSection(
                  title: '当前计划',
                  trailing: trailing,
                  children: [
                    if (stackedNotice)
                      StatusDot(notice.title, tone: Tone.warning),
                    leadWidget,
                    meters,
                    if (_claimError case final err?)
                      NoticeBanner(tone: Tone.error, title: err),
                    ActionBar(children: actions),
                  ],
                );
        },
      );
    },
  );
}

class _PlanLead extends StatelessWidget {
  const _PlanLead({
    required this.signedIn,
    required this.entitlement,
    required this.notice,
  });

  final bool signedIn;
  final AiEntitlementState? entitlement;
  final AiQuotaNotice? notice;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final wide = WidthClass.of(context) >= WidthClass.medium;
    final titleStyle = wide ? AppType.page : AppType.pagePhone;
    final muted = AppType.body.copyWith(color: palette.muted);

    final heading = !signedIn
        ? '登录领取 3 天免费试用'
        : aiPlanDisplayName(entitlement);
    final expiry = signedIn ? aiExpiryLabel(context, entitlement) : null;

    final String? note;
    if (!signedIn) {
      note = '云端联想、上下文纠错、润色与翻译。';
    } else if (entitlement == null) {
      note = null;
    } else if (entitlement!.unlimited) {
      note = 'AI 服务已激活 · 不限额度';
    } else if (entitlement!.canClaimTrial && !entitlement!.hasBonusHistory) {
      note =
          '可领取 ${entitlement!.trialDays} 天免费试用，含 '
          '${entitlement!.data['trialPredictTotal']} 次联想和 '
          '${entitlement!.data['trialTransformTotal']} 次润色与翻译。';
    } else if (notice != null) {
      note = notice!.detail;
    } else if (!entitlement!.active) {
      note = aiPlanStatusHeader(entitlement!);
    } else {
      note = null;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (expiry == null)
          Text(heading, style: titleStyle)
        else
          LayoutBuilder(
            builder: (context, constraints) => constraints.maxWidth >= 260
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    spacing: AppSpace.s12,
                    children: [
                      Flexible(child: Text(heading, style: titleStyle)),
                      Text(expiry, style: muted.merge(AppType.tabular)),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(heading, style: titleStyle),
                      Text(expiry, style: muted.merge(AppType.tabular)),
                    ],
                  ),
          ),
        if (note != null) Text(note, style: muted),
      ],
    );
  }
}

/// Stacks lead and CTA below 600 px, places them side by side from 600 px.
class _LeadRow extends StatelessWidget {
  const _LeadRow({required this.lead, required this.action});

  final Widget lead;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    final wide = WidthClass.of(context) >= WidthClass.medium;
    if (!wide) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: AppSpace.s16,
        children: [lead, action],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      spacing: AppSpace.s16,
      children: [
        Expanded(child: lead),
        action,
      ],
    );
  }
}
