import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../components/components.dart';

enum AiBillingAction { trial, buy, restore, web, redeem }

Duration _purchaseTimeout = const Duration(seconds: 45);

/// How long a native store purchase call may hold the global busy lock before
/// releasing unrelated buttons while keeping the same product locked.
Duration get aiBillingPurchaseTimeout => _purchaseTimeout;

@visibleForTesting
set aiBillingPurchaseTimeout(Duration value) => _purchaseTimeout = value;

/// Result of a billing or trial call, bound to the account that initiated it.
@immutable
class AiBillingOutcome {
  const AiBillingOutcome({
    required this.accountId,
    required this.tone,
    required this.message,
    this.isToast = false,
    this.isAccountSwitch = false,
    this.isRedeemError = false,
  });

  final Object? accountId;
  final Tone tone;
  final String message;
  final bool isToast;
  final bool isAccountSwitch;
  final bool isRedeemError;

  bool appliesTo(Object? currentAccountId) =>
      isAccountSwitch || accountId == currentAccountId;
}

/// Controller-scoped in-flight billing state shared by the AI plan card,
/// 我的, and the purchase window so calls survive close/reopen and cannot
/// double-fire across widgets.
class AiBillingFlight {
  AiBillingAction? action;
  final Set<String> activeProducts = <String>{};
  AiBillingOutcome? pendingOutcome;
  final Set<VoidCallback> listeners = <VoidCallback>{};
  bool Function(AiBillingOutcome outcome)? onDialogOutcome;
  bool Function(AiBillingOutcome outcome)? onCardOutcome;
  VoidCallback? onRedeemSuccess;

  void notify() {
    for (final listener in List.of(listeners)) {
      listener();
    }
  }

  /// Delivers an outcome to the currently open purchase dialog (or active card
  /// for trial claims). If no purchase dialog is open, shows an immediate toast
  /// via [controller] and queues the outcome once for the next reopen of the
  /// purchase window or 我的.
  void deliver(
    AppController controller,
    AiBillingOutcome outcome, {
    bool preferCard = false,
  }) {
    final currentAccount = controller.accountUser?.id;
    if (!outcome.appliesTo(currentAccount)) return;

    if (onDialogOutcome?.call(outcome) == true) {
      pendingOutcome = null;
      return;
    }
    if (preferCard && onCardOutcome?.call(outcome) == true) {
      pendingOutcome = null;
      return;
    }

    pendingOutcome = outcome;
    controller.showToast(outcome.message);
    notify();
  }

  /// Consumes and returns a queued outcome if it belongs to [currentAccountId].
  AiBillingOutcome? takePendingOutcome(Object? currentAccountId) {
    final outcome = pendingOutcome;
    if (outcome == null) return null;
    pendingOutcome = null;
    return outcome.appliesTo(currentAccountId) ? outcome : null;
  }

  void clearForeignOutcome(Object? currentAccountId) {
    final outcome = pendingOutcome;
    if (outcome != null && !outcome.appliesTo(currentAccountId)) {
      pendingOutcome = null;
    }
  }
}

final _flights = Expando<AiBillingFlight>();

AiBillingFlight aiBillingFlightOf(AppController controller) =>
    _flights[controller] ??= AiBillingFlight();

/// Runs an app-wide single-flight trial claim shared by [AiCurrentPlanCard],
/// 我的, and [AiSubscriptionDialog].
Future<void> runAiTrialClaim(
  AppController controller, {
  bool fromCard = false,
}) async {
  final flight = aiBillingFlightOf(controller);
  if (flight.action != null || controller.claimingAiTrial) return;
  final startAccount = controller.accountUser?.id;
  if (startAccount == null) return;

  flight.action = AiBillingAction.trial;
  flight.notify();
  try {
    if (controller.aiEntitlement == null) {
      await controller.refreshAiEntitlement();
      if (startAccount != controller.accountUser?.id) return;
      final refreshed = controller.aiEntitlement;
      if (refreshed != null && !refreshed.canClaimTrial) return;
    }
    await controller.claimAiTrial();
    flight.deliver(
      controller,
      AiBillingOutcome(
        accountId: startAccount,
        tone: Tone.accent,
        message: '已开启免费试用。',
        isToast: true,
      ),
      preferCard: fromCard,
    );
  } catch (error) {
    flight.deliver(
      controller,
      AiBillingOutcome(
        accountId: startAccount,
        tone: Tone.error,
        message: errorText(error),
      ),
      preferCard: fromCard,
    );
  } finally {
    if (flight.action == AiBillingAction.trial) {
      flight.action = null;
    }
    flight.notify();
  }
}
