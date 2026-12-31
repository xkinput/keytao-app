import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../platform/ime_accessibility.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell.dart' show AppShell;
import '../../shell_page.dart';
import '../account/login.dart';
import '../onboarding/ai_setup_guide.dart';
import 'ai_prediction_card.dart';
import 'ai_stats_card.dart';
import 'ai_workbench_card.dart';
import 'input_memory_card.dart';
import 'plans.dart';
import 'showcase.dart';

class AiPage extends StatefulWidget {
  const AiPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<AiPage> createState() => _AiPageState();
}

class _AiPageState extends State<AiPage> with WidgetsBindingObserver {
  final GlobalKey _guideKey = GlobalKey();
  final GlobalKey _predictionKey = GlobalKey();
  final GlobalKey _workbenchKey = GlobalKey();

  ImeAccessibilityState? _axStatus;
  bool _axBusy = false;
  bool _axFailed = false;
  bool _axRefreshPending = false;
  bool _axRequested = false;
  bool _axNeedsRefresh = false;
  bool _memoryRefreshed = false;
  bool _wasOnAiPage = false;
  int _axGeneration = 0;
  Timer? _axRestartCheck;
  Timer? _axTimeout;
  ValueListenable<bool>? _pageSettled;
  int? _knownAccountId;
  AiEntitlementState? _knownEntitlement;

  void _syncKnownEntitlement() {
    final userId = widget.controller.accountUser?.id;
    if (userId != _knownAccountId) {
      _knownAccountId = userId;
      _knownEntitlement = null;
    }
    if (userId != null) {
      final current = widget.controller.aiEntitlement;
      if (current != null) _knownEntitlement = current;
    }
  }

  AiEntitlementState? _effectiveEntitlement(AppController c) {
    final userId = c.accountUser?.id;
    if (userId == null) return null;
    return c.aiEntitlement ??
        (userId == _knownAccountId ? _knownEntitlement : null);
  }

  bool get _isMacOs => widget.controller.info.platform == BridgePlatform.macOs;

  bool _isVisiblePage() =>
      (widget.controller.activePage == AppPage.ai &&
          (_pageSettled?.value ?? true)) ||
      context.findAncestorWidgetOfExactType<AppShell>() == null;

  void _syncVisibilityAndCheck() {
    _syncKnownEntitlement();
    if (!mounted) return;
    final visible = _isVisiblePage();
    final becameVisible = visible && !_wasOnAiPage;
    _wasOnAiPage = visible;
    if (visible && (!_memoryRefreshed || becameVisible)) {
      _memoryRefreshed = true;
      unawaited(Future.microtask(widget.controller.refreshInputMemoryState));
    }
    if (!_isMacOs || !visible) return;
    if (!_axRequested || becameVisible || _axNeedsRefresh) {
      _axRequested = true;
      _axNeedsRefresh = false;
      unawaited(Future.microtask(_refreshAx));
    }
  }

  @override
  void initState() {
    super.initState();
    _syncKnownEntitlement();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_syncVisibilityAndCheck);
    widget.controller.activePageChanges.addListener(_syncVisibilityAndCheck);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final settled = PageVisibilityScope.settledOf(context);
    if (!identical(settled, _pageSettled)) {
      _pageSettled?.removeListener(_syncVisibilityAndCheck);
      _pageSettled = settled;
      _pageSettled?.addListener(_syncVisibilityAndCheck);
    }
    _syncVisibilityAndCheck();
  }

  @override
  void didUpdateWidget(covariant AiPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncVisibilityAndCheck);
      oldWidget.controller.activePageChanges.removeListener(
        _syncVisibilityAndCheck,
      );
      widget.controller.addListener(_syncVisibilityAndCheck);
      widget.controller.activePageChanges.addListener(_syncVisibilityAndCheck);
    }
    _syncKnownEntitlement();
    if (oldWidget.controller.info.platform != widget.controller.info.platform &&
        _isMacOs &&
        _axStatus == null &&
        !_axBusy) {
      _axRequested = false;
      _syncVisibilityAndCheck();
    }
  }

  @override
  void dispose() {
    _pageSettled?.removeListener(_syncVisibilityAndCheck);
    widget.controller.removeListener(_syncVisibilityAndCheck);
    widget.controller.activePageChanges.removeListener(_syncVisibilityAndCheck);
    WidgetsBinding.instance.removeObserver(this);
    _axGeneration++;
    _axRestartCheck?.cancel();
    _axTimeout?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_isMacOs || state != AppLifecycleState.resumed) return;
    if (_isVisiblePage()) {
      _axNeedsRefresh = false;
      unawaited(_refreshAx());
    } else {
      // Mark stale so returning to the AI page immediately re-reads permission.
      _axNeedsRefresh = true;
    }
  }

  Future<void> _refreshAx({int remainingChecks = 3}) async {
    if (_axBusy) {
      _axRefreshPending = true;
      return;
    }
    await _runAx(ImeAccessibility.check);
    if (mounted &&
        !_axBusy &&
        !_axFailed &&
        _axStatus == ImeAccessibilityState.needsRestart &&
        remainingChecks > 0) {
      _axRestartCheck = Timer(
        const Duration(seconds: 1),
        () => unawaited(_refreshAx(remainingChecks: remainingChecks - 1)),
      );
    }
  }

  Future<void> _runAx(
    Future<ImeAccessibilityState> Function() action, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    _axRestartCheck?.cancel();
    _axTimeout?.cancel();
    final generation = ++_axGeneration;
    setState(() {
      _axBusy = true;
      _axFailed = false;
    });
    final completer = Completer<ImeAccessibilityState>();
    _axTimeout = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(TimeoutException('accessibility check'));
      }
    });
    unawaited(
      action().then(
        (status) {
          if (!completer.isCompleted) completer.complete(status);
        },
        onError: (Object error, StackTrace stack) {
          if (!completer.isCompleted) completer.completeError(error, stack);
        },
      ),
    );
    try {
      final status = await completer.future;
      if (mounted && generation == _axGeneration) {
        setState(() => _axStatus = status);
      }
    } catch (_) {
      if (mounted && generation == _axGeneration) {
        setState(() => _axFailed = true);
      }
    } finally {
      _axTimeout?.cancel();
      _axTimeout = null;
      if (mounted && generation == _axGeneration) {
        setState(() => _axBusy = false);
        if (_axRefreshPending) {
          _axRefreshPending = false;
          unawaited(_refreshAx());
        }
      }
    }
  }

  AiAccessibilityStep _buildAccessibilityStep() {
    final status = _axFailed ? null : _axStatus;
    final checking = status == null && !_axFailed;
    final effective = status == ImeAccessibilityState.effective;
    final (badgeLabel, badgeTone) = switch (status) {
      ImeAccessibilityState.effective => ('已生效', Tone.success),
      ImeAccessibilityState.needsRestart => ('已授权，等待输入法重启生效', Tone.warning),
      ImeAccessibilityState.denied => ('未授权', Tone.warning),
      ImeAccessibilityState.notInstalled => ('未安装 KeyTao 输入法', Tone.warning),
      null => _axFailed ? ('无法获取权限状态', Tone.error) : ('正在检查…', Tone.neutral),
    };
    final checkTextButton =
        status == null || status == ImeAccessibilityState.notInstalled;
    final actions = <Widget>[
      if (status == ImeAccessibilityState.denied)
        AppButton(
          '前往授权',
          onPress: _axBusy
              ? null
              : () => _runAx(
                  () async {
                    await ImeAccessibility.request();
                    return ImeAccessibility.check();
                  },
                  timeout: const Duration(seconds: 6),
                ),
        ),
      if (status == ImeAccessibilityState.needsRestart)
        AppButton(
          '立即重启输入法',
          onPress: _axBusy
              ? null
              : () => _runAx(
                  ImeAccessibility.restart,
                  timeout: const Duration(seconds: 6),
                ),
        ),
      if (checkTextButton)
        AppButton(
          '检查状态',
          icon: AppIcons.refresh,
          busy: checking || _axBusy,
          onPress: _axBusy ? null : _refreshAx,
        )
      else
        AppIconButton(
          AppIcons.refresh,
          label: '检查状态',
          busy: _axBusy,
          onPress: _axBusy ? null : _refreshAx,
        ),
    ];

    return AiAccessibilityStep(
      effective: effective,
      badgeLabel: badgeLabel,
      badgeTone: badgeTone,
      description: effective
          ? '已在浏览器、Electron 等应用中启用 Tab 一键纠错'
          : '用于在浏览器、Electron 等应用中按 Tab 原地纠错和调用润色',
      actions: actions,
    );
  }

  bool _hasMeters(AppController c) {
    if (c.accountUser == null) return false;
    final e = c.aiEntitlement;
    if (e == null || e.unlimited) return false;
    return e.active || e.hasBonusHistory;
  }

  bool _guideAllDone(AppController c) {
    final signedIn = c.accountUser != null;
    final entitlement = _effectiveEntitlement(c);
    final step1Done = !signedIn
        ? false
        : entitlement == null
        ? true
        : (entitlement.active || entitlement.hasBonusQuota);
    final prediction = c.cloudPredictionSettings?.enabled == true;
    final axDone =
        !_isMacOs || (!_axFailed && _axStatus == ImeAccessibilityState.effective);
    return step1Done && prediction && axDone;
  }

  @override
  Widget build(BuildContext context) => VisibleListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => _buildPage(context),
  );

  Widget _buildPage(BuildContext context) {
    final c = widget.controller;
    final width = WidthClass.of(context);
    final signedIn = c.accountUser != null;
    final settings = c.cloudPredictionSettings;
    final entitlementLoading =
        signedIn && c.aiEntitlement == null && c.aiEntitlementError == null;
    final predictBlocked =
        signedIn && c.aiEntitlement != null && !c.aiEntitlement!.canUsePredict;
    final canEnablePredict =
        signedIn &&
        settings != null &&
        !c.busy &&
        !predictBlocked &&
        !entitlementLoading;

    final notice = c.aiQuotaNotice;
    final reason = notice?.reason ?? AiSubscriptionEntryReason.general;

    final compatibility = c.aiEntitlement?.data['clientCompatibility'];
    final upgradeRequired =
        compatibility is Map && compatibility['upgradeRequired'] == true;
    final rawUpgradeMessage = compatibility is Map
        ? (compatibility['upgradeMessage'] as String?)?.trim()
        : null;
    final upgradeMessage =
        (rawUpgradeMessage != null && rawUpgradeMessage.isNotEmpty)
        ? rawUpgradeMessage
        : 'AI 接口已升级，请更新至最新版 KeyTao App。';

    final planCard = AiCurrentPlanCard(
      key: const ValueKey('ai-plan-card'),
      controller: c,
      showUsage: true,
      showRefresh: true,
    );

    final Widget topSection;
    if (!signedIn) {
      topSection = planCard;
    } else if (_hasMeters(c) && width >= WidthClass.expanded) {
      topSection = PageColumns(
        key: const ValueKey('ai-top-columns'),
        flex: const [7, 5],
        equal: true,
        children: [
          planCard,
          AiAdoptionStatsCard(
            key: const ValueKey('ai-stats-card'),
            adoption: _effectiveEntitlement(c)?.data['adoption'],
            wide: false,
          ),
        ],
      );
    } else {
      topSection = Column(
        key: const ValueKey('ai-top-stack'),
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          planCard,
          AiAdoptionStatsCard(
            key: const ValueKey('ai-stats-card'),
            adoption: _effectiveEntitlement(c)?.data['adoption'],
            wide: width >= WidthClass.medium,
          ),
        ],
      );
    }

    final guideDone = _guideAllDone(c);
    final guide = AiSetupGuide(
      key: _guideKey,
      controller: c,
      autoCollapseWhenReady: true,
      enablePrediction: canEnablePredict
          ? () => c.saveCloudPrediction(enabled: true)
          : null,
      accessibility: _isMacOs ? _buildAccessibilityStep() : null,
      onOpenPlan: () => c.accountUser == null && c.bridgeReady
          ? showAccountDialog(context, c)
          : showAiSubscriptionDialog(context, c, reason: reason),
    );

    final leftColumn = LayoutBuilder(
      builder: (context, constraints) {
        final bounded = constraints.hasBoundedHeight;
        final prediction = AiPredictionCard(key: _predictionKey, controller: c);
        final memory = InputMemoryCard(
          key: const ValueKey('ai-input-memory-card'),
          controller: c,
        );
        return Column(
          mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            prediction,
            Flexible(
              flex: bounded ? 1 : 0,
              fit: bounded ? FlexFit.tight : FlexFit.loose,
              child: memory,
            ),
          ],
        );
      },
    );

    return ShellPage(
      controller: c,
      page: AppPage.ai,
      children: [
        if (upgradeRequired)
          NoticeBanner(
            key: const ValueKey('ai-upgrade-required-banner'),
            tone: Tone.warning,
            title: upgradeMessage,
            actions: [
              AppButton(
                '前往下载新版',
                icon: AppIcons.externalLink,
                onPress: () => c.open(installPageUrl),
              ),
            ],
          ),
        KeyedSubtree(key: const ValueKey('ai-top-section'), child: topSection),
        if (!guideDone) guide,
        PageColumns(
          key: const ValueKey('ai-work-columns'),
          flex: const [5, 7],
          equal: true,
          children: [
            leftColumn,
            AiWorkbenchCard(
              key: _workbenchKey,
              controller: c,
            ),
          ],
        ),
        AiFeatureShowcase(
          key: const ValueKey('ai-feature-showcase'),
          controller: c,
        ),
        if (guideDone) guide,
      ],
    );
  }
}
