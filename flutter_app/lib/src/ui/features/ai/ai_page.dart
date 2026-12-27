import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:forui/forui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../../platform/ime_accessibility.dart';
import '../../../rust/api/types.dart';
import 'showcase.dart';
import 'plans.dart';
import '../../app_icons.dart';
import '../../login.dart';
import '../../onboarding.dart' show AiSetupGuide;
import '../../theme.dart';
import '../../widgets.dart';

class AiPage extends StatelessWidget {
  const AiPage({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) => AppPageBody(
    controller: controller,
    page: AppPage.ai,
    fullWidth: true,
    spacing: 0,
    children: [
      HairlineGridSection(
        children: [
          HairlineGridCell(child: AiServiceSection(controller: controller)),
        ],
      ),
    ],
  );
}

class AiServiceSection extends StatefulWidget {
  const AiServiceSection({super.key, required this.controller});

  final AppController controller;

  @override
  State<AiServiceSection> createState() => _AiServiceSectionState();
}

class _AiServiceSectionState extends State<AiServiceSection> {
  bool _showAdvanced = false;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final c = widget.controller;
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final dark = colors.brightness == Brightness.dark;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final settings = c.cloudPredictionSettings;
    final editable = settings != null && c.accountUser != null && !c.busy;
    final predictBlocked =
        c.accountUser != null &&
        c.aiEntitlement != null &&
        !c.aiEntitlement!.canUsePredict;
    final canTogglePredict = editable && (settings.enabled || !predictBlocked);
    final notice = c.aiQuotaNotice;
    final reason = notice?.reason ?? AiSubscriptionEntryReason.general;
    final exhaustion = notice?.title;
    final compatibility = c.aiEntitlement?.data['clientCompatibility'];
    final upgradeRequired =
        compatibility is Map && compatibility['upgradeRequired'] == true;
    final upgradeMessage = compatibility is Map
        ? compatibility['upgradeMessage'] as String?
        : null;
    const amber = Color(0xFFD97706);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        const EyebrowLabel('KeyTao AI 智能服务'),
        if (upgradeRequired)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: amber.withValues(alpha: dark ? .18 : .10),
              border: Border.all(
                color: amber.withValues(alpha: dark ? .45 : .32),
              ),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    Icon(
                      AppIcons.alertTriangle,
                      size: 16,
                      color: dark ? const Color(0xFFFBBF24) : amber,
                    ),
                    Text(
                      upgradeMessage ?? 'AI 接口已升级，请更新至最新版 KeyTao App。',
                      style: typography.sm.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                ActionButton(
                  '前往下载新版',
                  primary: true,
                  compact: true,
                  onPress: () => c.open('$repositoryUrl/releases'),
                ),
              ],
            ),
          ),
        AiCurrentPlanCard(controller: c, showUsage: true, showRefresh: true),
        if (c.accountUser != null)
          _AiAdoptionStatsCard(
            adoption: c.aiEntitlement?.data['adoption'],
            compact: c.isMobile,
          ),
        if (exhaustion != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: amber.withValues(alpha: dark ? .18 : .10),
              border: Border.all(
                color: amber.withValues(alpha: dark ? .45 : .32),
              ),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    Icon(
                      AppIcons.alertCircle,
                      size: 16,
                      color: dark ? const Color(0xFFFBBF24) : amber,
                    ),
                    Text(
                      exhaustion,
                      style: typography.sm.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                ActionButton(
                  c.aiEntitlement!.trial || c.aiEntitlement!.expired
                      ? '继续订阅使用'
                      : '升级额度',
                  primary: true,
                  compact: true,
                  onPress: () =>
                      showAiSubscriptionDialog(context, c, reason: reason),
                ),
              ],
            ),
          ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.card,
            border: Border.all(color: colors.border),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: EdgeInsets.all(c.isMobile ? 14 : 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                SwitchSetting(
                  '云端联想与纠错',
                  value: settings?.enabled ?? false,
                  onChanged: canTogglePredict
                      ? (value) => c.saveCloudPrediction(enabled: value)
                      : null,
                ),
                if (predictBlocked && !(settings?.enabled ?? false))
                  Container(
                    key: const ValueKey('ai-predict-quota-blocked'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: colors.secondary,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Text(
                          '当前无可用云端联想额度（用完即停，不自动续费），开通或购买方案后可开启。',
                          style: typography.xs.copyWith(
                            color: colors.mutedForeground,
                          ),
                        ),
                        ActionButton(
                          '查看方案',
                          compact: true,
                          onPress: () => showAiSubscriptionDialog(
                            context,
                            c,
                            reason: reason,
                          ),
                        ),
                      ],
                    ),
                  ),
                Text(
                  '开启后，最近上屏文字与下划线预编辑候选会发送到 KeyTao 服务器生成实时联想与错别字纠错（已覆盖 macOS / Windows / Linux / iOS / Android）。',
                  style: typography.xs.copyWith(color: colors.mutedForeground),
                ),
                if (c.accountUser == null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: colors.secondary,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        Text(
                          '请先登录 KeyTao 账号以开启云端联想',
                          style: typography.xs.copyWith(
                            color: colors.mutedForeground,
                          ),
                        ),
                        ActionButton(
                          '前往登录',
                          compact: true,
                          onPress: c.bridgeReady
                              ? () => showAccountDialog(context, c)
                              : null,
                        ),
                      ],
                    ),
                  ),
                if (settings != null && settings.enabled) ...[
                  Divider(height: 1, color: colors.border),
                  SwitchSetting(
                    '输入中联想与预编辑纠错',
                    value: settings.composing,
                    onChanged: editable
                        ? (value) => c.saveCloudPrediction(composing: value)
                        : null,
                  ),
                  Text(
                    '在拼音、双拼或整句下划线未上屏阶段即可补全候选并一键整句纠错，无需退格。',
                    style: typography.xs.copyWith(
                      color: colors.mutedForeground,
                    ),
                  ),
                  Divider(height: 1, color: colors.border),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      key: const ValueKey('ai-prediction-advanced-toggle'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () =>
                          setState(() => _showAdvanced = !_showAdvanced),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '高级调节',
                                style: typography.sm.copyWith(
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            Text(
                              '${settings.trigger == CloudPredictionTriggerDto.auto ? '自动' : '空格'} · ${settings.delayMs} ms',
                              style: typography.xs.copyWith(
                                color: colors.mutedForeground,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              _showAdvanced
                                  ? AppIcons.chevronUp
                                  : AppIcons.chevronDown,
                              size: 16,
                              color: colors.mutedForeground,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (_showAdvanced) ...[
                    ChoiceSetting<CloudPredictionTriggerDto>(
                      label: '触发方式',
                      value: settings.trigger,
                      options: const {
                        CloudPredictionTriggerDto.auto: '自动',
                        CloudPredictionTriggerDto.space: '空格',
                      },
                      onChanged: editable
                          ? (value) => c.saveCloudPrediction(trigger: value)
                          : null,
                    ),
                    SliderSetting(
                      label: '延迟',
                      value: settings.delayMs.clamp(200, 1500).toDouble(),
                      min: 200,
                      max: 1500,
                      divisions: 26,
                      unit: ' ms',
                      onChanged: editable
                          ? (value) =>
                                c.saveCloudPrediction(delayMs: value.round())
                          : null,
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
        _AiTransformWorkbenchCard(controller: c),
        AiFeatureShowcase(controller: c),
        AiSetupGuide(
          controller: c,
          enablePrediction: editable
              ? () => c.saveCloudPrediction(enabled: true)
              : null,
          accessibilityBuilder: isMacOs
              ? (onEffectiveChanged) =>
                    ImeAccessibilityCard(onEffectiveChanged: onEffectiveChanged)
              : null,
          onOpenPlan: () => c.accountUser == null && c.bridgeReady
              ? showAccountDialog(context, c)
              : showAiSubscriptionDialog(context, c, reason: reason),
        ),
      ],
    );
  }
}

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
  Timer? _restartCheck;

  void _reportEffective(bool effective) {
    if (_lastReportedEffective == effective) return;
    _lastReportedEffective = effective;
    widget.onEffectiveChanged?.call(effective);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _restartCheck?.cancel();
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
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      final status = await action();
      if (mounted) {
        setState(() => _status = status);
        _reportEffective(status == ImeAccessibilityState.effective);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _failed = true);
        _reportEffective(false);
      }
    } finally {
      if (mounted) {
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
    final (label, description, color) = switch (status) {
      ImeAccessibilityState.effective => (
        '已生效',
        '已在浏览器、Electron 等应用中启用 Tab 一键纠错',
        palette.success,
      ),
      ImeAccessibilityState.needsRestart => (
        '已授权，等待输入法重启生效',
        null,
        Colors.amber.shade700,
      ),
      ImeAccessibilityState.denied => (
        '未授权',
        '用于在浏览器、Electron 等富文本应用中按 Tab 原地纠错',
        Colors.amber.shade700,
      ),
      ImeAccessibilityState.notInstalled => (
        '未安装 KeyTao 输入法',
        null,
        palette.muted,
      ),
      null => (_failed ? '无法获取权限状态' : '正在检查…', null, palette.muted),
    };

    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.ground,
        border: Border.all(color: palette.hairline),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(
                  '跨应用一键纠错权限（辅助功能）',
                  style: context.theme.typography.body.sm.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
                StatusPill(label, color: color),
              ],
            ),
            if (description != null)
              Text(
                description,
                style: context.theme.typography.body.xs.copyWith(
                  color: palette.muted,
                ),
              ),
            ActionRow(
              children: [
                if (status == ImeAccessibilityState.denied)
                  ActionButton(
                    '前往授权',
                    compact: true,
                    onPress: _busy
                        ? null
                        : () => _run(() async {
                            await ImeAccessibility.request();
                            return ImeAccessibility.check();
                          }),
                  ),
                if (status == ImeAccessibilityState.needsRestart)
                  ActionButton(
                    '立即重启输入法',
                    compact: true,
                    onPress: _busy
                        ? null
                        : () => _run(ImeAccessibility.restart),
                  ),
                ActionButton(
                  '检查状态',
                  compact: true,
                  icon: AppIcons.refresh,
                  iconOnly:
                      status == ImeAccessibilityState.effective ||
                      status == ImeAccessibilityState.needsRestart,
                  tooltip: '检查状态',
                  onPress: _busy ? null : _refresh,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _AiAdoptionStatsCard extends StatefulWidget {
  const _AiAdoptionStatsCard({required this.adoption, required this.compact});

  final Object? adoption;
  final bool compact;

  @override
  State<_AiAdoptionStatsCard> createState() => _AiAdoptionStatsCardState();
}

class _AiAdoptionStatsCardState extends State<_AiAdoptionStatsCard> {
  String _period = 'total';

  Map<String, dynamic> _periodMap() {
    final root = widget.adoption;
    if (root is Map) {
      final bucket = root[_period];
      if (bucket is Map) {
        return bucket.cast<String, dynamic>();
      }
    }
    return const {};
  }

  int _intOf(Map<String, dynamic> data, String key) {
    final value = data[key];
    return value is num ? value.toInt() : 0;
  }

  String _pctOf(Map<String, dynamic> data, String key) {
    final value = data[key];
    if (value is! num) return '—';
    return '${(value.toDouble() * 100).toStringAsFixed(1)}%';
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final data = _periodMap();
    final wordCommits = _intOf(data, 'wordCommits');
    final spaceCommits = _intOf(data, 'spaceWordCommits');
    final tabCommits = _intOf(data, 'tabWordCommits');
    final aiShown = _intOf(data, 'aiShownCount');
    final aiAccepted = _intOf(data, 'aiAcceptedCount');
    final aiTab = _intOf(data, 'aiAcceptedTabCount');
    final aiSpace = _intOf(data, 'aiAcceptedSpaceCount');
    final aiOther = _intOf(data, 'aiAcceptedOtherCount');
    final corrShown = _intOf(data, 'aiCorrectionShownCount');
    final corrAccepted = _intOf(data, 'aiCorrectionAcceptedCount');
    final adoptionRate = _pctOf(data, 'adoptionRate');
    final contributionRate = _pctOf(data, 'aiContributionRate');
    final correctionRate = _pctOf(data, 'correctionAdoptionRate');

    Widget periodChip(String key, String label) {
      final selected = _period == key;
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => setState(() => _period = key),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: selected
                  ? colors.primary.withValues(alpha: .14)
                  : colors.secondary,
              border: Border.all(
                color: selected
                    ? colors.primary.withValues(alpha: .35)
                    : colors.border,
              ),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              label,
              style: typography.xs.copyWith(
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? colors.primary : colors.mutedForeground,
              ),
            ),
          ),
        ),
      );
    }

    Widget metricTile({
      required String title,
      required String value,
      required String detail,
    }) {
      return Expanded(
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: colors.secondary.withValues(alpha: .55),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4,
            children: [
              Text(
                title,
                style: typography.xs.copyWith(color: colors.mutedForeground),
              ),
              Text(
                value,
                style: typography.lg.copyWith(fontWeight: FontWeight.w700),
              ),
              Text(
                detail,
                style: typography.xs.copyWith(color: colors.mutedForeground),
              ),
            ],
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: EdgeInsets.all(widget.compact ? 14 : 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(
                  '输入统计与 AI 采用率',
                  style: typography.sm.copyWith(fontWeight: FontWeight.w600),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    periodChip('today', '今日'),
                    periodChip('month', '本月'),
                    periodChip('total', '累计'),
                  ],
                ),
              ],
            ),
            Row(
              spacing: 8,
              children: [
                metricTile(
                  title: 'AI 推荐采用率',
                  value: adoptionRate,
                  detail: '采用 $aiAccepted / 展示 $aiShown',
                ),
                metricTile(
                  title: '选词输入量',
                  value: '$wordCommits 词',
                  detail: '空格 $spaceCommits · Tab $tabCommits',
                ),
                if (!widget.compact)
                  metricTile(
                    title: 'AI 贡献占比',
                    value: contributionRate,
                    detail: corrShown > 0
                        ? '纠错采用 $correctionRate ($corrAccepted/$corrShown)'
                        : 'Tab $aiTab · 空格 $aiSpace · 点选 $aiOther',
                  ),
              ],
            ),
            Text(
              '仅统计选词与采用次数，绝不记录或上传任何输入词条内容。',
              style: typography.xs.copyWith(color: colors.mutedForeground),
            ),
          ],
        ),
      ),
    );
  }
}

class _AiTransformWorkbenchCard extends StatefulWidget {
  const _AiTransformWorkbenchCard({required this.controller});

  final AppController controller;

  @override
  State<_AiTransformWorkbenchCard> createState() =>
      _AiTransformWorkbenchCardState();
}

class _AiTransformWorkbenchCardState extends State<_AiTransformWorkbenchCard> {
  static const _styles = [
    ('natural', '自然'),
    ('formal', '正式'),
    ('concise', '简洁'),
    ('casual', '口语'),
  ];
  static const _languages = [
    ('en', '英语 EN'),
    ('zh', '中文'),
    ('ja', '日语'),
    ('ko', '韩语'),
    ('fr', '法语'),
    ('de', '德语'),
    ('es', '西班牙语'),
    ('ru', '俄语'),
  ];

  final TextEditingController _inputController = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  bool _translate = false;
  bool _liveMode = false;
  String _style = 'natural';
  String _targetLang = 'en';
  bool _loading = false;
  String? _output;
  String? _error;
  AiSubscriptionEntryReason? _subscriptionReason;
  bool _copied = false;
  Timer? _liveDebounce;
  Timer? _copiedTimer;
  int _requestId = 0;
  int _lastHandledNonce = 0;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_syncLaunchRequest);
    _syncLaunchRequest();
  }

  @override
  void didUpdateWidget(covariant _AiTransformWorkbenchCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_syncLaunchRequest);
      widget.controller.addListener(_syncLaunchRequest);
    }
    _syncLaunchRequest();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncLaunchRequest);
    _liveDebounce?.cancel();
    _copiedTimer?.cancel();
    _inputController.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _syncLaunchRequest() {
    final req = widget.controller.aiWorkbenchRequest;
    if (req == null || req.nonce == _lastHandledNonce) return;
    _lastHandledNonce = req.nonce;
    if (!mounted) return;
    setState(() {
      _translate = req.translate;
      _liveMode = req.live;
      _error = null;
      _subscriptionReason = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inputFocus.requestFocus();
    });
    if (_inputController.text.trim().isNotEmpty) {
      unawaited(_runTransform());
    }
  }

  void _onInputChanged(String value) {
    _liveDebounce?.cancel();
    if (!_liveMode || widget.controller.aiTransformBlockedNotice != null)
      return;
    if (value.trim().isEmpty) {
      setState(() {
        _loading = false;
        _output = null;
        _error = null;
        _subscriptionReason = null;
      });
      return;
    }
    _liveDebounce = Timer(const Duration(milliseconds: 750), () {
      if (mounted &&
          _liveMode &&
          widget.controller.aiTransformBlockedNotice == null) {
        unawaited(_runTransform());
      }
    });
  }

  Future<void> _runTransform() async {
    _liveDebounce?.cancel();
    final blocked = widget.controller.aiTransformBlockedNotice;
    if (blocked != null) {
      setState(() {
        _loading = false;
        _output = null;
        _error = '${blocked.title}：${blocked.detail}';
        _subscriptionReason = blocked.reason;
      });
      return;
    }
    final text = _inputController.text.trim();
    if (text.isEmpty) {
      setState(() {
        _output = null;
        _error = '请输入需要处理的内容。';
        _subscriptionReason = null;
      });
      return;
    }
    final reqId = ++_requestId;
    setState(() {
      _loading = true;
      _error = null;
      _subscriptionReason = null;
      _copied = false;
    });
    final outcome = await widget.controller.runAiTransform(
      text: text,
      translate: _translate,
      style: _style,
      targetLang: _targetLang,
    );
    if (!mounted || reqId != _requestId) return;
    setState(() {
      _loading = false;
      if (outcome.result != null) {
        _output = !_translate && outcome.result == text ? null : outcome.result;
        _error = !_translate && outcome.result == text
            ? '当前表达已很通顺，无需修改。'
            : null;
        _subscriptionReason = null;
      } else {
        _output = null;
        _error = outcome.error ?? 'AI 服务暂时不可用，请重试。';
        _subscriptionReason = outcome.subscriptionReason;
      }
    });
  }

  Future<void> _copyResult() async {
    final text = _output;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final c = widget.controller;
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final signedIn = c.accountUser != null;
    final blockedNotice = c.aiTransformBlockedNotice;
    final workbenchEnabled = signedIn && blockedNotice == null;
    final dark = colors.brightness == Brightness.dark;
    const amber = Color(0xFFD97706);

    Widget chip(
      String label, {
      required bool selected,
      required VoidCallback onTap,
    }) {
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: selected ? colors.primary : colors.secondary,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              label,
              style: typography.xs.copyWith(
                color: selected ? colors.primaryForeground : colors.foreground,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      key: const ValueKey('ai-transform-workbench'),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: EdgeInsets.all(c.isMobile ? 14 : 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(
                  'AI 润色与翻译工作台',
                  style: typography.sm.copyWith(fontWeight: FontWeight.w600),
                ),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    chip(
                      '润色',
                      selected: !_translate,
                      onTap: () {
                        setState(() => _translate = false);
                        if (workbenchEnabled &&
                            _inputController.text.trim().isNotEmpty) {
                          unawaited(_runTransform());
                        }
                      },
                    ),
                    chip(
                      '翻译',
                      selected: _translate,
                      onTap: () {
                        setState(() => _translate = true);
                        if (workbenchEnabled &&
                            _inputController.text.trim().isNotEmpty) {
                          unawaited(_runTransform());
                        }
                      },
                    ),
                    chip(
                      _translate ? '边输边译' : '边输边润色',
                      selected: _liveMode,
                      onTap: () {
                        final next = !_liveMode;
                        setState(() => _liveMode = next);
                        if (next &&
                            workbenchEnabled &&
                            _inputController.text.trim().isNotEmpty) {
                          unawaited(_runTransform());
                        }
                      },
                    ),
                  ],
                ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: _translate
                  ? _languages
                        .map(
                          (item) => chip(
                            item.$2,
                            selected: _targetLang == item.$1,
                            onTap: () {
                              setState(() => _targetLang = item.$1);
                              if (workbenchEnabled &&
                                  _inputController.text.trim().isNotEmpty) {
                                unawaited(_runTransform());
                              }
                            },
                          ),
                        )
                        .toList()
                  : _styles
                        .map(
                          (item) => chip(
                            item.$2,
                            selected: _style == item.$1,
                            onTap: () {
                              setState(() => _style = item.$1);
                              if (workbenchEnabled &&
                                  _inputController.text.trim().isNotEmpty) {
                                unawaited(_runTransform());
                              }
                            },
                          ),
                        )
                        .toList(),
            ),
            if (blockedNotice != null)
              Container(
                key: const ValueKey('ai-workbench-quota-blocked'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: amber.withValues(alpha: dark ? .18 : .10),
                  border: Border.all(
                    color: amber.withValues(alpha: dark ? .45 : .32),
                  ),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2,
                      children: [
                        Text(
                          blockedNotice.title,
                          style: typography.xs.copyWith(
                            fontWeight: FontWeight.w600,
                            color: colors.foreground,
                          ),
                        ),
                        Text(
                          blockedNotice.detail,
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
                        ActionButton(
                          '刷新',
                          compact: true,
                          onPress: c.refreshAiEntitlement,
                        ),
                        ActionButton(
                          blockedNotice.actionLabel,
                          primary: true,
                          compact: true,
                          onPress: () => showAiSubscriptionDialog(
                            context,
                            c,
                            reason: blockedNotice.reason,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            FTextField.multiline(
              control: FTextFieldControl.managed(
                controller: _inputController,
                onChange: (value) => _onInputChanged(value.text),
              ),
              focusNode: _inputFocus,
              minLines: 2,
              maxLines: 4,
              enabled: workbenchEnabled,
              hint: !signedIn
                  ? '请先登录 KeyTao 账号以使用 AI 润色、翻译、边输边译与边输边润色'
                  : blockedNotice != null
                  ? '${blockedNotice.title}，${blockedNotice.detail}'
                  : _liveMode
                  ? (_translate
                        ? '输入内容后停顿片刻，将自动实时译为目标语言…'
                        : '输入内容后停顿片刻，将自动按所选风格实时润色…')
                  : (_translate ? '输入要翻译的文字…' : '输入要润色的文字…'),
            ),
            if (_loading || _output != null || _error != null)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: colors.secondary.withValues(alpha: 0.6),
                  border: Border.all(color: colors.border),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: _loading
                    ? Row(
                        spacing: 8,
                        children: [
                          const SizedBox.square(
                            dimension: 14,
                            child: FCircularProgress(),
                          ),
                          Text(
                            _translate ? '正在生成译文…' : '正在生成润色建议…',
                            style: typography.xs.copyWith(
                              color: colors.mutedForeground,
                            ),
                          ),
                        ],
                      )
                    : _output != null
                    ? Text(
                        _output!,
                        style: typography.sm.copyWith(
                          color: colors.foreground,
                          fontWeight: FontWeight.w500,
                        ),
                      )
                    : Text(
                        _error ?? '',
                        style: typography.xs.copyWith(
                          color: colors.mutedForeground,
                        ),
                      ),
              ),
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(
                  isMacOs
                      ? 'macOS 也可在任意输入框按 ⌃⌥T 边译 / ⌃⌥P 边润，按 Ctrl+回车 直接替换。'
                      : c.isMobile
                      ? '移动端也可在系统键盘工具栏点击 AI，直接开启边输边译或边输边润色。'
                      : '桌面端可随时右键状态栏输入法图标，快速打开 AI 润色与翻译、边输边译或边输边润色。',
                  style: typography.xs.copyWith(color: colors.mutedForeground),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    if (_subscriptionReason != null)
                      ActionButton(
                        '升级额度',
                        primary: true,
                        compact: true,
                        onPress: () => showAiSubscriptionDialog(
                          context,
                          c,
                          reason: _subscriptionReason!,
                        ),
                      ),
                    if (_output != null)
                      ActionButton(
                        _copied ? '已复制' : '复制结果',
                        compact: true,
                        onPress: _copyResult,
                      ),
                    ActionButton(
                      _translate ? '立即翻译' : '立即润色',
                      primary: true,
                      compact: true,
                      onPress: workbenchEnabled && !_loading
                          ? _runTransform
                          : null,
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
