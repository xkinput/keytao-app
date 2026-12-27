import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// Cloud prediction and inline correction toggle card with advanced tuning.
class AiPredictionCard extends StatefulWidget {
  const AiPredictionCard({super.key, required this.controller});

  final AppController controller;

  @override
  State<AiPredictionCard> createState() => _AiPredictionCardState();
}

class _AiPredictionCardState extends State<AiPredictionCard> {
  /// User-controlled override for the advanced disclosure; null follows
  /// viewport width (expanded on desktop >= 840, collapsed below).
  bool? _showAdvancedOverride;
  int? _previewDelayMs;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final width = WidthClass.of(context);

    final signedIn = c.accountUser != null;
    final settings = c.cloudPredictionSettings;
    final enabled = settings?.enabled ?? false;
    final entitlementLoading =
        signedIn && c.aiEntitlement == null && c.aiEntitlementError == null;
    final predictBlocked =
        signedIn && c.aiEntitlement != null && !c.aiEntitlement!.canUsePredict;
    final editable = signedIn && settings != null && !c.busy;
    // The switch can always be turned off when editable, but never turned on
    // without available quota or while quota is loading.
    final canTogglePredict =
        editable && (enabled || (!predictBlocked && !entitlementLoading));

    final (statusLine, statusTone, statusKey) = !signedIn
        ? ('请先登录 KeyTao 账号以开启云端联想', Tone.neutral, null)
        : entitlementLoading
        ? (null, Tone.neutral, null)
        : enabled && predictBlocked
        ? ('云端联想与纠错已暂停', Tone.warning, const ValueKey('ai-predict-quota-blocked'))
        : !enabled && predictBlocked
        ? (
            '当前无可用云端联想额度（用完即停，不自动续费），开通或购买方案后可开启。',
            Tone.warning,
            const ValueKey('ai-predict-quota-blocked'),
          )
        : (null, Tone.neutral, null);

    final showAdvanced =
        _showAdvancedOverride ?? (width >= WidthClass.expanded);
    final delayMs = (_previewDelayMs ?? settings?.delayMs ?? 650).clamp(
      200,
      1500,
    );
    final triggerText = settings?.trigger == CloudPredictionTriggerDto.space
        ? '空格'
        : '自动';

    return AppCard(
      title: '云端联想与纠错',
      trailing: [
        AppSwitch(
          key: const ValueKey('ai-cloud-prediction-switch'),
          label: '云端联想与纠错',
          value: signedIn && enabled,
          onChanged: canTogglePredict
              ? (value) => c.saveCloudPrediction(enabled: value)
              : null,
        ),
      ],
      children: [
        if (statusLine case final line?)
          StatusDot(line, key: statusKey, tone: statusTone),
        Text(
          '开启后，最近上屏文字与下划线预编辑候选会发送到 KeyTao 服务器生成实时联想与错别字纠错。',
          style: AppType.body.copyWith(color: palette.muted),
        ),
        if (signedIn && settings != null && settings.enabled)
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(height: 1, color: palette.line),
              _InlineRow(
                tall: true,
                label: '输入中联想与预编辑纠错',
                description: '在拼音、双拼或整句下划线未上屏阶段即可补全候选并一键整句纠错，无需退格。',
                enabled: editable,
                control: AppSwitch(
                  label: '输入中联想与预编辑纠错',
                  value: settings.composing,
                  onChanged: editable
                      ? (value) => c.saveCloudPrediction(composing: value)
                      : null,
                ),
              ),
              _TopBorderRow(
                color: palette.line,
                child: Pressable(
                  key: const ValueKey('ai-prediction-advanced-toggle'),
                  label: '高级调节，$triggerText · $delayMs ms',
                  expanded: showAdvanced,
                  bounce: false,
                  ringInside: true,
                  radius: AppRadius.sm,
                  onPress: () =>
                      setState(() => _showAdvancedOverride = !showAdvanced),
                  builder: (context, state) => ColoredBox(
                    color: switch (state) {
                      PressState.hovered => palette.hover,
                      PressState.pressed => palette.control,
                      _ => const Color(0x00000000),
                    },
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: density.row),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpace.s4,
                        ),
                        child: LayoutBuilder(
                          builder: (context, constraints) => Row(
                            spacing: AppSpace.s12,
                            children: [
                              Expanded(
                                child: Text('高级调节', style: density.labelStyle),
                              ),
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: constraints.maxWidth * .7,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  spacing: AppSpace.s8,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        '$triggerText · $delayMs ms',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: density.labelStyle
                                            .merge(AppType.tabular)
                                            .copyWith(color: palette.muted),
                                      ),
                                    ),
                                    Icon(
                                      showAdvanced
                                          ? AppIcons.chevronUp
                                          : AppIcons.chevronDown,
                                      size: AppIconSize.small,
                                      color: palette.muted,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (showAdvanced) ...[
                _TopBorderRow(
                  color: palette.line,
                  child: _TriggerRow(
                    value: settings.trigger,
                    onChanged: editable
                        ? (value) => c.saveCloudPrediction(trigger: value)
                        : null,
                  ),
                ),
                _TopBorderRow(
                  color: palette.line,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: AppSpace.s8),
                    child: AppSlider(
                      label: '延迟',
                      value: settings.delayMs.clamp(200, 1500).toDouble(),
                      min: 200,
                      max: 1500,
                      step: 50,
                      format: (value) => '${value.round()} ms',
                      onChanged: editable
                          ? (value) =>
                                setState(() => _previewDelayMs = value.round())
                          : null,
                      onChangeEnd: editable
                          ? (value) {
                              final rounded = value.round();
                              setState(() => _previewDelayMs = null);
                              c.saveCloudPrediction(delayMs: rounded);
                            }
                          : null,
                    ),
                  ),
                ),
              ],
            ],
          ),
      ],
    );
  }
}

class _TopBorderRow extends StatelessWidget {
  const _TopBorderRow({required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      child,
      Positioned(
        left: 0,
        right: 0,
        top: 0,
        height: 1,
        child: ColoredBox(color: color),
      ),
    ],
  );
}

class _InlineRow extends StatelessWidget {
  const _InlineRow({
    required this.label,
    this.description,
    this.tall = false,
    this.enabled = true,
    required this.control,
  });

  final String label;
  final String? description;
  final bool tall;
  final bool enabled;
  final Widget control;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: tall ? density.rowTall : density.row,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          vertical: tall ? AppSpace.s8 : AppSpace.s4,
        ),
        child: Row(
          spacing: AppSpace.s12,
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: density.labelStyle.copyWith(
                      color: enabled ? palette.ink : palette.unselected,
                    ),
                  ),
                  if (description case final text?)
                    Text(
                      text,
                      style: AppType.caption.copyWith(color: palette.muted),
                    ),
                ],
              ),
            ),
            control,
          ],
        ),
      ),
    );
  }
}

class _TriggerRow extends StatelessWidget {
  const _TriggerRow({required this.value, required this.onChanged});

  final CloudPredictionTriggerDto value;
  final ValueChanged<CloudPredictionTriggerDto>? onChanged;

  static const _options = {
    CloudPredictionTriggerDto.auto: '自动',
    CloudPredictionTriggerDto.space: '空格',
  };

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final density = AppDensity.of(context);
      final palette = AppPalette.of(context);
      final beside = SettingTile.hasRoom(
        context,
        constraints.maxWidth + 2 * AppSpace.s16,
        '触发方式',
        _options.values,
      );
      final segmented = Segmented<CloudPredictionTriggerDto>(
        label: '触发方式',
        options: _options,
        value: value,
        full: !beside,
        onChanged: onChanged,
      );
      if (beside) {
        return ConstrainedBox(
          constraints: BoxConstraints(minHeight: density.row),
          child: Padding(
            padding: EdgeInsets.symmetric(
              vertical: density.isTouch ? AppSpace.s8 : AppSpace.s4,
            ),
            child: Row(
              spacing: AppSpace.s12,
              children: [
                Expanded(
                  child: Text(
                    '触发方式',
                    style: density.labelStyle.copyWith(
                      color: onChanged == null
                          ? palette.unselected
                          : palette.ink,
                    ),
                  ),
                ),
                segmented,
              ],
            ),
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpace.s8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: [
            Text(
              '触发方式',
              style: density.labelStyle.copyWith(
                color: onChanged == null ? palette.unselected : palette.ink,
              ),
            ),
            segmented,
          ],
        ),
      );
    },
  );
}
