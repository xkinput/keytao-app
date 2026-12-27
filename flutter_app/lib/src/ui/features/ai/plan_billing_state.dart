import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../billing/billing_service.dart'
    show
        StoreBillingService,
        StorePurchaseResult,
        StorePurchaseStatus,
        StoreRestoreReport,
        StoreRestoreTimeoutException;
import '../../components/components.dart';

enum AiBillingAction { trial, buy, restore, web, redeem }

Duration _purchaseTimeout = const Duration(seconds: 45);
Duration get aiBillingPurchaseTimeout => _purchaseTimeout;

@visibleForTesting
set aiBillingPurchaseTimeout(Duration value) => _purchaseTimeout = value;

/// One-shot message of a billing or trial call, bound to its initiating account.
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
  final bool isToast, isAccountSwitch, isRedeemError;
}

/// Controller-scoped in-flight billing state shared by the AI plan card,
/// 我的, and the purchase window.
class AiBillingFlight implements Listenable {
  static final _signedOutKey = Object();

  AiBillingAction? action;
  final Set<String> activeProducts = {};
  bool restoreInFlight = false;
  int _restoreRunId = 0;
  final Map<Object, AiBillingOutcome> _pending = {};
  final Set<VoidCallback> listeners = {};
  bool Function(AiBillingOutcome)? onDialogOutcome;
  final List<bool Function(AiBillingOutcome)> cardHandlers = [];
  VoidCallback? onRedeemSuccess;

  @override
  void addListener(VoidCallback listener) => listeners.add(listener);

  @override
  void removeListener(VoidCallback listener) => listeners.remove(listener);

  Object _key(Object? accountId) => accountId ?? _signedOutKey;

  void notify() {
    for (final listener in List.of(listeners)) {
      listener();
    }
  }

  void deliver(
    AppController controller,
    AiBillingOutcome outcome, {
    bool preferCard = false,
  }) {
    final current = controller.accountUser?.id;
    if (!outcome.isAccountSwitch && outcome.accountId != current) {
      _pending[_key(outcome.accountId)] = outcome;
      return;
    }
    if (onDialogOutcome?.call(outcome) == true) return;
    if (preferCard && cardHandlers.reversed.toList().any((h) => h(outcome))) {
      return;
    }
    _pending[_key(outcome.isAccountSwitch ? current : outcome.accountId)] =
        outcome;
    controller.showToast(outcome.message);
    notify();
  }

  AiBillingOutcome? takePendingOutcome(Object? accountId) =>
      _pending.remove(_key(accountId));
}

final _flights = Expando<AiBillingFlight>();

AiBillingFlight aiBillingFlightOf(AppController controller) =>
    _flights[controller] ??= AiBillingFlight();

bool isBillingRouteActive(BuildContext context) {
  if (!context.mounted) return false;
  final route = ModalRoute.of(context);
  return route == null || route.isActive;
}

Future<void> runAiTrialClaim(
  AppController controller, {
  bool fromCard = false,
}) async {
  final flight = aiBillingFlightOf(controller);
  final account = controller.accountUser?.id;
  if (account == null || flight.action != null || controller.claimingAiTrial) {
    return;
  }
  if (controller.aiEntitlement case final e? when !e.canClaimTrial) return;

  flight.action = AiBillingAction.trial;
  flight.notify();
  try {
    if (controller.aiEntitlement == null) {
      await controller.refreshAiEntitlement();
      if (account != controller.accountUser?.id) return;
      if (controller.aiEntitlement case final e? when !e.canClaimTrial) return;
    }
    await controller.claimAiTrial();
    flight.deliver(
      controller,
      AiBillingOutcome(
        accountId: account,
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
        accountId: account,
        tone: Tone.error,
        message: errorText(error),
      ),
      preferCard: fromCard,
    );
  } finally {
    if (flight.action == AiBillingAction.trial) flight.action = null;
    flight.notify();
  }
}

AiBillingOutcome storePurchaseOutcome(
  Object? accountId,
  StorePurchaseResult result,
) => switch (result.status) {
  StorePurchaseStatus.verified => AiBillingOutcome(
    accountId: accountId,
    tone: Tone.accent,
    message: '订阅已同步。',
    isToast: true,
  ),
  StorePurchaseStatus.paidUnverified => AiBillingOutcome(
    accountId: accountId,
    tone: Tone.error,
    message: result.accountSwitched
        ? '账号已切换，请恢复购买。'
        : result.message == null
        ? '已收到扣款，但订单尚未完成验证，请点击「恢复购买」完成同步。'
        : '${result.message} 已收到扣款，请点击「恢复购买」完成同步。',
    isAccountSwitch: result.accountSwitched,
  ),
  StorePurchaseStatus.foreignAccount => AiBillingOutcome(
    accountId: accountId,
    tone: Tone.accent,
    message: '该订单属于其他账号，请登录购买时的账号后恢复。',
  ),
  StorePurchaseStatus.pending => AiBillingOutcome(
    accountId: accountId,
    tone: Tone.accent,
    message: '购买等待确认。',
  ),
  StorePurchaseStatus.cancelled => AiBillingOutcome(
    accountId: accountId,
    tone: Tone.accent,
    message: '购买已取消。',
  ),
  StorePurchaseStatus.error => AiBillingOutcome(
    accountId: accountId,
    tone: Tone.error,
    message: result.message ?? '应用商店购买失败，请重试。',
  ),
};

AiBillingOutcome _restoreOutcome(Object account, StoreRestoreReport report) {
  if (report.restored > 0 && report.failed == 0) {
    return AiBillingOutcome(
      accountId: account,
      tone: Tone.accent,
      message: '购买已恢复。',
      isToast: true,
    );
  }
  if (report.restored > 0 && report.failed > 0) {
    return AiBillingOutcome(
      accountId: account,
      tone: Tone.error,
      message: '已恢复 ${report.restored} 笔订单，另有 ${report.failed} 笔验证失败，请稍后重试恢复购买。',
    );
  }
  if (report.failed > 0) {
    return AiBillingOutcome(
      accountId: account,
      tone: Tone.error,
      message: '有 ${report.failed} 笔订单验证失败，请稍后重试恢复购买。',
    );
  }
  if (report.foreign > 0) {
    return AiBillingOutcome(
      accountId: account,
      tone: Tone.accent,
      message: '这些订单属于其他账号，请登录购买时的账号后恢复。',
    );
  }
  return AiBillingOutcome(
    accountId: account,
    tone: Tone.accent,
    message: '没有可恢复的购买。',
  );
}

Future<void> runAiStoreRestore(AppController controller) async {
  final store = controller.billingService;
  final flight = aiBillingFlightOf(controller);
  final account = controller.accountUser?.id;
  if (store is! StoreBillingService ||
      account == null ||
      flight.action != null ||
      flight.restoreInFlight ||
      controller.claimingAiTrial) {
    return;
  }
  final runId = ++flight._restoreRunId;
  flight.action = AiBillingAction.restore;
  flight.restoreInFlight = true;
  flight.notify();
  var timedOut = false;
  final timer = Timer(aiBillingPurchaseTimeout, () {
    timedOut = true;
    if (flight._restoreRunId == runId) {
      flight.restoreInFlight = false;
      if (flight.action == AiBillingAction.restore) flight.action = null;
    }
    flight.deliver(
      controller,
      AiBillingOutcome(
        accountId: account,
        tone: Tone.accent,
        message: '应用商店响应较慢，可切换其他操作或稍后重试恢复购买。',
      ),
    );
    flight.notify();
  });
  try {
    final report = await store.restorePurchasesDetailed(
      timeout: aiBillingPurchaseTimeout,
      onLateReport: (lateReport) {
        flight.deliver(controller, _restoreOutcome(account, lateReport));
      },
    );
    flight.deliver(controller, _restoreOutcome(account, report));
  } on StoreRestoreTimeoutException catch (error) {
    if (!timedOut) {
      timedOut = true;
      flight.deliver(
        controller,
        AiBillingOutcome(
          accountId: account,
          tone: Tone.accent,
          message: error.message ?? '应用商店响应较慢，可切换其他操作或稍后重试恢复购买。',
        ),
      );
    }
  } catch (error) {
    if (!timedOut || flight._restoreRunId == runId) {
      flight.deliver(
        controller,
        AiBillingOutcome(
          accountId: account,
          tone: Tone.error,
          message: errorText(error),
        ),
      );
    }
  } finally {
    timer.cancel();
    if (flight._restoreRunId == runId) {
      flight.restoreInFlight = false;
      if (flight.action == AiBillingAction.restore) {
        flight.action = null;
      }
    }
    flight.notify();
  }
}
