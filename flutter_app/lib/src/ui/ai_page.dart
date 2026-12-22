import 'dart:async';

import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import '../platform/ime_accessibility.dart';
import '../rust/api/types.dart';
import 'ai_feature_showcase.dart';
import 'ai_subscription_dialog.dart';
import 'app_icons.dart';
import 'login.dart';
import 'onboarding.dart' show AiSetupGuide;
import 'theme.dart';
import 'widgets.dart';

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
  Widget build(BuildContext context) {
    final c = widget.controller;
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final dark = colors.brightness == Brightness.dark;
    final isMacOs = c.info.platform == BridgePlatform.macOs;
    final settings = c.cloudPredictionSettings;
    final editable = settings != null && c.accountUser != null && !c.busy;
    final reason =
        c.aiEntitlement?.exhaustionReason ?? AiSubscriptionEntryReason.general;
    final exhaustion = switch (reason) {
      AiSubscriptionEntryReason.trialExhausted => '体验用量已用完',
      AiSubscriptionEntryReason.trialExpired => '3 天免费体验已结束',
      AiSubscriptionEntryReason.dailyQuotaExceeded => '今日 AI 用量已用完',
      AiSubscriptionEntryReason.monthlyQuotaExceeded => '本月 AI 用量已用完',
      _ => null,
    };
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
                  onChanged: editable
                      ? (value) => c.saveCloudPrediction(enabled: value)
                      : null,
                ),
                Text(
                  '开启后，最近上屏文字与下划线预编辑候选会发送到 KeyTao 服务器生成实时联想与错别字纠错（已覆盖 macOS / Windows / Linux / iOS / Android）。',
                  style: typography.xs.copyWith(
                    color: colors.mutedForeground,
                  ),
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
                  InkWell(
                    key: const ValueKey('ai-prediction-advanced-toggle'),
                    borderRadius: BorderRadius.circular(8),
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
        AiFeatureShowcase(controller: c),
        AiSetupGuide(
            controller: c,
            enablePrediction: editable
                ? () => c.saveCloudPrediction(enabled: true)
                : null,
            accessibilityBuilder: isMacOs
                ? (onEffectiveChanged) => ImeAccessibilityCard(
                    onEffectiveChanged: onEffectiveChanged,
                  )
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
