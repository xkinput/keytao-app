import 'dart:async';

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
import 'plans.dart';
import 'showcase.dart';

class AiPage extends StatefulWidget {
  const AiPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<AiPage> createState() => _AiPageState();
}

class _AiPageState extends State<AiPage> with WidgetsBindingObserver {
  ImeAccessibilityState? _axStatus;
  bool _axBusy = false;
  bool _axFailed = false;
  bool _axRefreshPending = false;
  bool _axRequested = false;
  int _axGeneration = 0;
  Timer? _axRestartCheck;
  Timer? _axTimeout;
  bool _workbenchHasOutput = false;

  bool get _isMacOs => widget.controller.info.platform == BridgePlatform.macOs;

  bool _isVisiblePage() =>
      widget.controller.activePage == AppPage.ai ||
      context.findAncestorWidgetOfExactType<AppShell>() == null;

  void _maybeStartAxCheck() {
    if (!_isMacOs || _axRequested || !mounted || !_isVisiblePage()) return;
    _axRequested = true;
    unawaited(Future.microtask(_refreshAx));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_maybeStartAxCheck);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _maybeStartAxCheck();
  }

  @override
  void didUpdateWidget(covariant AiPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_maybeStartAxCheck);
      widget.controller.addListener(_maybeStartAxCheck);
    }
    if (oldWidget.controller.info.platform != widget.controller.info.platform &&
        _isMacOs &&
        _axStatus == null &&
        !_axBusy) {
      _axRequested = false;
      _maybeStartAxCheck();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_maybeStartAxCheck);
    WidgetsBinding.instance.removeObserver(this);
    _axGeneration++;
    _axRestartCheck?.cancel();
    _axTimeout?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isMacOs && state == AppLifecycleState.resumed && _isVisiblePage()) {
      unawaited(_refreshAx());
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

  Future<void> _runAx(Future<ImeAccessibilityState> Function() action) async {
    _axRestartCheck?.cancel();
    _axTimeout?.cancel();
    final generation = ++_axGeneration;
    setState(() {
      _axBusy = true;
      _axFailed = false;
    });
    final completer = Completer<ImeAccessibilityState>();
    _axTimeout = Timer(const Duration(seconds: 3), () {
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
              : () => _runAx(() async {
                  await ImeAccessibility.request();
                  return ImeAccessibility.check();
                }),
        ),
      if (status == ImeAccessibilityState.needsRestart)
        AppButton(
          '立即重启输入法',
          onPress: _axBusy ? null : () => _runAx(ImeAccessibility.restart),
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
    final entitlement = c.aiEntitlement;
    final active =
        entitlement?.active == true || entitlement?.hasBonusQuota == true;
    final prediction = c.cloudPredictionSettings?.enabled == true;
    final axDone = !_isMacOs || (!_axFailed && _axStatus == ImeAccessibilityState.effective);
    return active && prediction && axDone;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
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
      controller: c,
      showUsage: true,
      showRefresh: true,
    );

    final Widget topSection;
    if (!signedIn) {
      topSection = planCard;
    } else if (_hasMeters(c) && width >= WidthClass.expanded) {
      topSection = PageColumns(
        flex: const [7, 5],
        equal: true,
        children: [
          planCard,
          AiAdoptionStatsCard(
            adoption: c.aiEntitlement?.data['adoption'],
            wide: false,
          ),
        ],
      );
    } else {
      topSection = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s16,
        children: [
          planCard,
          AiAdoptionStatsCard(
            adoption: c.aiEntitlement?.data['adoption'],
            wide: width >= WidthClass.medium,
          ),
        ],
      );
    }

    final guideDone = _guideAllDone(c);
    final guide = AiSetupGuide(
      key: ValueKey('ai-setup-guide-$guideDone'),
      controller: c,
      enablePrediction: canEnablePredict
          ? () => c.saveCloudPrediction(enabled: true)
          : null,
      accessibility: _isMacOs ? _buildAccessibilityStep() : null,
      onOpenPlan: () => c.accountUser == null && c.bridgeReady
          ? showAccountDialog(context, c)
          : showAiSubscriptionDialog(context, c, reason: reason),
    );

    final equalWorkRow =
        signedIn && (c.aiTransformBlockedNotice == null || _workbenchHasOutput);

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
                onPress: () => c.open('$repositoryUrl/releases'),
              ),
            ],
          ),
        topSection,
        if (!guideDone) guide,
        PageColumns(
          flex: const [5, 7],
          equal: equalWorkRow,
          children: [
            AiPredictionCard(controller: c),
            AiWorkbenchCard(
              controller: c,
              onHasOutputChanged: (has) {
                if (_workbenchHasOutput != has && mounted) {
                  setState(() => _workbenchHasOutput = has);
                }
              },
            ),
          ],
        ),
        AiFeatureShowcase(controller: c),
        if (guideDone) guide,
      ],
    );
  }
}

/// Standalone macOS accessibility card kept for direct embedding if needed.
class ImeAccessibilityCard extends StatefulWidget {
  const ImeAccessibilityCard({super.key, this.onEffectiveChanged});

  final ValueChanged<bool>? onEffectiveChanged;

  @override
  State<ImeAccessibilityCard> createState() => _ImeAccessibilityCardState();
}

class _ImeAccessibilityCardState extends State<ImeAccessibilityCard>
    with WidgetsBindingObserver {
  ImeAccessibilityState? _status;
  bool _busy = false;
  bool _failed = false;
  bool _lastReportedEffective = false;
  bool _refreshPending = false;
  int _generation = 0;
  Timer? _restartCheck;
  Timer? _timeout;

  void _reportEffective(bool effective) {
    if (_lastReportedEffective == effective) return;
    _lastReportedEffective = effective;
    widget.onEffectiveChanged?.call(effective);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(Future.microtask(_refresh));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _generation++;
    _restartCheck?.cancel();
    _timeout?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_refresh());
  }

  Future<void> _refresh({int remainingChecks = 3}) async {
    if (_busy) {
      _refreshPending = true;
      return;
    }
    await _run(ImeAccessibility.check);
    if (mounted &&
        !_busy &&
        !_failed &&
        _status == ImeAccessibilityState.needsRestart &&
        remainingChecks > 0) {
      _restartCheck = Timer(
        const Duration(seconds: 1),
        () => unawaited(_refresh(remainingChecks: remainingChecks - 1)),
      );
    }
  }

  Future<void> _run(Future<ImeAccessibilityState> Function() action) async {
    _restartCheck?.cancel();
    _timeout?.cancel();
    final generation = ++_generation;
    setState(() {
      _busy = true;
      _failed = false;
    });
    final completer = Completer<ImeAccessibilityState>();
    _timeout = Timer(const Duration(seconds: 3), () {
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
      if (mounted && generation == _generation) {
        setState(() => _status = status);
        _reportEffective(status == ImeAccessibilityState.effective);
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => _failed = true);
        _reportEffective(false);
      }
    } finally {
      _timeout?.cancel();
      _timeout = null;
      if (mounted && generation == _generation) {
        setState(() => _busy = false);
        if (_refreshPending) {
          _refreshPending = false;
          unawaited(_refresh());
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final status = _failed ? null : _status;
    final (label, description, tone) = switch (status) {
      ImeAccessibilityState.effective => (
        '已生效',
        '已在浏览器、Electron 等应用中启用 Tab 一键纠错',
        Tone.success,
      ),
      ImeAccessibilityState.needsRestart => (
        '已授权，等待输入法重启生效',
        null,
        Tone.warning,
      ),
      ImeAccessibilityState.denied => (
        '未授权',
        '用于在浏览器、Electron 等富文本应用中按 Tab 原地纠错',
        Tone.warning,
      ),
      ImeAccessibilityState.notInstalled => (
        '未安装 KeyTao 输入法',
        null,
        Tone.warning,
      ),
      null => (
        _failed ? '无法获取权限状态' : '正在检查…',
        null,
        _failed ? Tone.error : Tone.neutral,
      ),
    };
    final iconOnlyCheck =
        status == ImeAccessibilityState.effective ||
        status == ImeAccessibilityState.needsRestart;

    return AppCard(
      title: '跨应用一键纠错权限（辅助功能）',
      trailing: [StatusBadge(label, tone: tone)],
      children: [
        if (description != null)
          Text(description, style: AppType.body.copyWith(color: palette.muted)),
        ActionBar(
          children: [
            if (status == ImeAccessibilityState.denied)
              AppButton(
                '前往授权',
                onPress: _busy
                    ? null
                    : () => _run(() async {
                        await ImeAccessibility.request();
                        return ImeAccessibility.check();
                      }),
              ),
            if (status == ImeAccessibilityState.needsRestart)
              AppButton(
                '立即重启输入法',
                onPress: _busy ? null : () => _run(ImeAccessibility.restart),
              ),
            if (iconOnlyCheck)
              AppIconButton(
                AppIcons.refresh,
                label: '检查状态',
                busy: _busy,
                onPress: _busy ? null : _refresh,
              )
            else
              AppButton(
                '检查状态',
                icon: AppIcons.refresh,
                busy: _busy,
                onPress: _busy ? null : _refresh,
              ),
          ],
        ),
      ],
    );
  }
}
