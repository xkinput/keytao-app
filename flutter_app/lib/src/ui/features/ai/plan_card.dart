import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../account/login.dart';
import 'plan_billing_state.dart';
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
  Object? _account;
  (Tone, String)? _cardOutcome;
  bool _checkedPendingInModal = false;

  AppController get c => widget.controller;
  AiBillingFlight get _flight => aiBillingFlightOf(c);
  bool get _claiming =>
      _flight.action == AiBillingAction.trial || c.claimingAiTrial;

  @override
  void initState() {
    super.initState();
    _account = c.accountUser?.id;
    c.addListener(_onControllerChanged);
    _flight.listeners.add(_onFlightChanged);
    _flight.cardHandlers.add(_handleCardOutcome);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_checkedPendingInModal &&
        context.findAncestorWidgetOfExactType<DialogPane>() != null) {
      _checkedPendingInModal = true;
      final queued = _flight.takePendingOutcome(c.accountUser?.id);
      if (queued != null) {
        _cardOutcome = (queued.tone, queued.message);
      }
    }
  }

  @override
  void dispose() {
    c.removeListener(_onControllerChanged);
    _flight.listeners.remove(_onFlightChanged);
    _flight.cardHandlers.remove(_handleCardOutcome);
    super.dispose();
  }

  void _onControllerChanged() {
    final current = c.accountUser?.id;
    if (_account != current) {
      _account = current;
      final queued = context.findAncestorWidgetOfExactType<DialogPane>() != null
          ? _flight.takePendingOutcome(current)
          : null;
      if (mounted) {
        setState(
          () => _cardOutcome = queued == null
              ? null
              : (queued.tone, queued.message),
        );
      }
    }
  }

  void _onFlightChanged() {
    if (mounted) setState(() {});
  }

  bool _handleCardOutcome(AiBillingOutcome outcome) {
    if (!isBillingRouteActive(context)) return false;
    if (outcome.isToast) {
      showToast(context, outcome.message);
      setState(() => _cardOutcome = null);
      return true;
    }
    setState(() => _cardOutcome = (outcome.tone, outcome.message));
    return true;
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _cardOutcome = null;
    });
    try {
      await c.refreshAiEntitlement();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _claimTrial() async {
    if (_claiming) return;
    setState(() => _cardOutcome = null);
    await runAiTrialClaim(c, fromCard: true);
  }

  void _openLogin(BuildContext context) {
    final inPopup = ModalRoute.of(context) is PopupRoute;
    final host = inPopup ? Navigator.of(context).context : context;
    if (inPopup) {
      closeAccountDialogIfOpen();
    }
    unawaited(
      showAccountDialog(
        host,
        c,
        onSignedIn: () => unawaited(runAiTrialClaim(c, fromCard: true)),
      ),
    );
  }

  void _openSubscription(
    BuildContext context, {
    AiSubscriptionEntryReason reason = AiSubscriptionEntryReason.general,
  }) {
    unawaited(showAiSubscriptionDialog(context, c, reason: reason));
  }

  @override
  Widget build(BuildContext context) => SliceListenableBuilder(
    listenable: c.aiPageListenable,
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
      final failedWithoutData =
          signedIn && entitlement == null && entitlementError != null;
      final refreshFailedWithData =
          signedIn && entitlement != null && entitlementError != null;
      final rawNotice = c.aiQuotaNotice;
      // Only show the cloud-prediction quota notice when prediction itself is
      // unavailable. When prediction still has quota left (e.g. ai-daily with
      // only transform at 0, or ai-pack with remaining bonus quota), do not
      // claim cloud prediction is paused/exhausted.
      final cardNotice =
          rawNotice != null && entitlement != null && !entitlement.canUsePredict
          ? rawNotice
          : null;
      final hasMeters = widget.showUsage && aiHasUsageMeters(entitlement);

      return LayoutBuilder(
        builder: (context, constraints) {
          final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
          final inlineNotice =
              !loading &&
              !failedWithoutData &&
              cardNotice != null &&
              constraints.maxWidth / scale >= 310;
          final stackedNotice =
              !loading && !failedWithoutData && cardNotice != null && !inlineNotice;

          final trailing = <Widget>[
            if (inlineNotice) StatusDot(cardNotice.title, tone: Tone.warning),
            if (hero &&
                widget.showRefresh &&
                signedIn &&
                !loading &&
                !failedWithoutData)
              AppIconButton(
                AppIcons.refresh,
                label: '刷新额度',
                busy: _refreshing,
                onPress: _refresh,
              ),
          ];

          final unverifiedBanner = c.hasUnverifiedStoreOrders
              ? AiUnverifiedPaymentBanner(controller: c)
              : null;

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
                          Expanded(
                            child: Text(
                              '正在读取 AI 用量…',
                              style: AppType.body.copyWith(color: palette.ink),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Skeleton(lines: 2, label: '正在读取 AI 用量…'),
                  ],
                );
              },
            );
            final children = [?unverifiedBanner, body];
            return hero
                ? AppCard(
                    look: CardLook.hero,
                    title: '当前计划',
                    trailing: trailing,
                    children: children,
                  )
                : PageSection(title: '当前计划', children: children);
          }

          if (failedWithoutData) {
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
                        Expanded(
                          child: Text(
                            entitlementError,
                            style: AppType.body.copyWith(color: palette.ink),
                          ),
                        ),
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
            final children = [?unverifiedBanner, body];
            return hero
                ? AppCard(
                    look: CardLook.hero,
                    title: '当前计划',
                    children: children,
                  )
                : PageSection(title: '当前计划', children: children);
          }

          final canDirectClaim =
              signedIn &&
              entitlement != null &&
              entitlement.canClaimTrial &&
              !entitlement.hasBonusHistory;
          final calm =
              signedIn &&
              entitlement != null &&
              (entitlement.unlimited || (hasMeters && cardNotice == null));

          final String ctaLabel;
          if (!signedIn || canDirectClaim) {
            ctaLabel = '开启试用';
          } else if (entitlement!.unlimited) {
            ctaLabel = '查看';
          } else if (!hasMeters) {
            ctaLabel = cardNotice != null ? '继续订阅使用' : '订阅';
          } else if (cardNotice != null ||
              (entitlement.active && !entitlement.canUseTransform)) {
            ctaLabel = '升级额度';
          } else if (entitlement.active) {
            ctaLabel = '升级';
          } else {
            ctaLabel = '订阅';
          }

          final VoidCallback? ctaPress = !signedIn
              ? (c.bridgeReady ? () => _openLogin(context) : null)
              : canDirectClaim
              ? _claimTrial
              : () => _openSubscription(
                  context,
                  reason:
                      rawNotice?.reason ?? AiSubscriptionEntryReason.general,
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
              notice: cardNotice,
              hasMeters: hasMeters,
            ),
          );

          final refreshErrorBanner = refreshFailedWithData
              ? NoticeBanner(
                  tone: Tone.error,
                  title: entitlementError,
                  actions: [
                    AppButton(
                      '刷新用量',
                      icon: AppIcons.refresh,
                      busy: _refreshing,
                      onPress: _refresh,
                    ),
                  ],
                )
              : null;

          final outcomeBanner = _cardOutcome == null
              ? null
              : NoticeBanner(tone: _cardOutcome!.$1, title: _cardOutcome!.$2);

          if (!hasMeters) {
            final content = <Widget>[
              if (stackedNotice) StatusDot(cardNotice.title, tone: Tone.warning),
              ?unverifiedBanner,
              ?refreshErrorBanner,
              _LeadRow(lead: leadWidget, action: cta),
              ?outcomeBanner,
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
                      StatusDot(cardNotice.title, tone: Tone.warning),
                    ?unverifiedBanner,
                    ?refreshErrorBanner,
                    leadWidget,
                    meters,
                    ?outcomeBanner,
                  ],
                )
              : PageSection(
                  title: '当前计划',
                  trailing: trailing,
                  children: [
                    if (stackedNotice)
                      StatusDot(cardNotice.title, tone: Tone.warning),
                    ?unverifiedBanner,
                    ?refreshErrorBanner,
                    leadWidget,
                    meters,
                    ?outcomeBanner,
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
    required this.hasMeters,
  });

  final bool signedIn;
  final AiEntitlementState? entitlement;
  final AiQuotaNotice? notice;
  final bool hasMeters;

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
    } else if (!hasMeters && !entitlement!.active) {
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
