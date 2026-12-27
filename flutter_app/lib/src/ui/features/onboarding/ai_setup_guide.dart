import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// Inline macOS accessibility step state rendered directly inside step 3 of
/// [AiSetupGuide].
class AiAccessibilityStep {
  const AiAccessibilityStep({
    required this.effective,
    required this.badgeLabel,
    required this.badgeTone,
    required this.description,
    this.actions = const [],
  });

  final bool effective;
  final String badgeLabel;
  final Tone badgeTone;
  final String description;
  final List<Widget> actions;
}

/// AI 使用引导 on the AI page: what is left to do before the AI works, and a
/// field to try it in.
class AiSetupGuide extends StatefulWidget {
  const AiSetupGuide({
    super.key,
    required this.controller,
    required this.enablePrediction,
    this.accessibility,
    this.accessibilityBuilder,
    this.onOpenPlan,
  });

  final AppController controller;
  final VoidCallback? enablePrediction;
  final AiAccessibilityStep? accessibility;
  final Widget Function(ValueChanged<bool> onEffectiveChanged)?
  accessibilityBuilder;
  final VoidCallback? onOpenPlan;

  @override
  State<AiSetupGuide> createState() => _AiSetupGuideState();
}

class _AiSetupGuideState extends State<AiSetupGuide> {
  final _practice = TextEditingController();
  bool _accessibilityEffective = false;

  /// Closed for those who are done. It never closes by itself: the last step
  /// is the one to try then.
  late bool _expanded = _doneCount < _count;

  bool get _active {
    final entitlement = widget.controller.aiEntitlement;
    return entitlement?.active == true || entitlement?.hasBonusQuota == true;
  }

  bool get _prediction =>
      widget.controller.cloudPredictionSettings?.enabled == true;
  bool get _hasAccessibility =>
      widget.accessibility != null || widget.accessibilityBuilder != null;
  bool get _axEffective =>
      widget.accessibility?.effective ?? _accessibilityEffective;
  int get _count => _hasAccessibility ? 3 : 2;
  int get _doneCount => [
    _active,
    _prediction,
    _hasAccessibility && _axEffective,
  ].where((done) => done).length;

  void _handleAccessibilityEffective(bool effective) {
    if (_accessibilityEffective == effective || !mounted) return;
    setState(() => _accessibilityEffective = effective);
  }

  @override
  void dispose() {
    _practice.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _doneCount == _count;
    final state = ready ? '核心配置已就绪' : '已完成 $_doneCount / $_count';
    final (setupSteps, tryStep) = _steps(context);
    final twoColumns = WidthClass.of(context) >= WidthClass.expanded;

    return AppCard(
      children: [
        Pressable(
          label: '$_title，$state',
          expanded: _expanded,
          bounce: false,
          onPress: () => setState(() => _expanded = !_expanded),
          builder: (context, _) => ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: AppDensity.of(context).control,
            ),
            child: Row(
              spacing: AppSpace.s8,
              children: [
                Expanded(
                  child: Wrap(
                    spacing: AppSpace.s8,
                    runSpacing: AppSpace.s4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Text(_title, style: AppType.title),
                      StatusBadge(
                        state,
                        tone: ready ? Tone.success : Tone.neutral,
                      ),
                    ],
                  ),
                ),
                Icon(
                  _expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                  size: AppIconSize.normal,
                  color: AppPalette.of(context).muted,
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          if (twoColumns)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: AppSpace.s48,
              children: [
                Expanded(
                  flex: 7,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: AppSpace.s16,
                    children: setupSteps,
                  ),
                ),
                Expanded(flex: 5, child: tryStep),
              ],
            )
          else
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s16,
              children: [...setupSteps, tryStep],
            ),
      ],
    );
  }

  static const _title = 'AI 使用引导';

  (List<Widget>, Widget) _steps(BuildContext context) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    final muted = AppType.body.copyWith(color: palette.muted);
    final entitlement = c.aiEntitlement;

    final step1Description = _active
        ? null
        : c.accountUser == null
        ? '登录后可免费开启 3 天试用体验'
        : entitlement?.canClaimTrial == true
        ? '可免费开启 ${entitlement!.trialDays} 天试用体验'
        : null;

    final step2Description = _prediction
        ? null
        : !_active
        ? '完成第 1 步后即可开启'
        : '输入时自动获取上下文智能联想与纠错';

    final setupSteps = <Widget>[
      _Step(
        1,
        done: _active,
        title: _active ? '已登录并开通 AI 服务' : '登录并开通 AI 服务',
        description: step1Description,
        actions: _active || widget.onOpenPlan == null
            ? const []
            : [
                AppButton(
                  c.accountUser == null ? '去登录' : '去开通',
                  onPress: widget.onOpenPlan,
                ),
              ],
      ),
      _Step(
        2,
        done: _prediction,
        title: _prediction ? '已开启云端联想' : '开启云端联想',
        description: step2Description,
        actions: _prediction || !_active || widget.enablePrediction == null
            ? const []
            : [AppButton('立即开启', onPress: widget.enablePrediction)],
      ),
      if (widget.accessibility case final ax?)
        _Step(
          3,
          done: ax.effective,
          title: ax.effective ? '已授予辅助功能权限' : '授予辅助功能权限',
          badge: StatusBadge(ax.badgeLabel, tone: ax.badgeTone),
          description: ax.description,
          actions: ax.actions,
        )
      else if (widget.accessibilityBuilder case final builder?)
        _Step(
          3,
          done: _accessibilityEffective,
          title: _accessibilityEffective ? '已授予辅助功能权限' : '授予辅助功能权限',
          description: _accessibilityEffective
              ? null
              : '用于在浏览器、Electron 等应用中按 Tab 原地纠错和调用润色',
          below: builder(_handleAccessibilityEffective),
        ),
    ];

    final tryStep = _Step(
      _count + 1,
      title: '体验 AI 润色与翻译',
      below: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s8,
        children: [
          if (_hasAccessibility)
            Text.rich(
              TextSpan(
                text: '在下方或任意编辑器选中文字，按 ',
                children: [
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.s4,
                      ),
                      decoration: AppDecoration(
                        color: palette.control,
                        radius: AppRadius.xs,
                      ),
                      child: const Text('⌃⌥A', style: AppType.body),
                    ),
                  ),
                  const TextSpan(text: ' 呼出 AI 润色与翻译。'),
                ],
              ),
              style: muted,
            )
          else
            Text(
              c.isMobile
                  ? '在下方或任意应用切换到 KeyTao 键盘，点击工具栏的 AI 按钮体验润色、翻译、边输边译与边输边润色。'
                  : '在下方输入一句话，右键状态栏输入法图标，选择「AI 润色与翻译」。',
              style: muted,
            ),
          AppTextField(
            label: '练习输入',
            hideLabel: true,
            controller: _practice,
            lines: 2,
            placeholder: '在这里输入一句话，然后试用 AI 润色或翻译',
          ),
        ],
      ),
    );

    return (setupSteps, tryStep);
  }
}

class _Step extends StatelessWidget {
  const _Step(
    this.number, {
    this.done = false,
    required this.title,
    this.badge,
    this.description,
    this.actions = const [],
    this.below,
  });

  final int number;
  final bool done;
  final String title;
  final Widget? badge;
  final String? description;
  final List<Widget> actions;
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final headerText = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: AppSpace.s8,
          runSpacing: AppSpace.s4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(title, style: AppType.strong),
            ?badge,
          ],
        ),
        if (description case final text?)
          Text(text, style: AppType.body.copyWith(color: palette.muted)),
      ],
    );

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: AppSpace.s12,
      children: [
        Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: AppDecoration(
            color: done ? palette.successBackground : null,
            gradient: done ? null : palette.softFill,
            radius: AppRadius.full,
          ),
          child: done
              ? Icon(
                  AppIcons.check,
                  size: 12,
                  color: palette.successForeground,
                  semanticLabel: '已完成',
                )
              : Text(
                  '$number',
                  textScaler: TextScaler.noScaling,
                  style: AppType.label.copyWith(color: palette.onAccentSoft),
                ),
        ),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              if (actions.isEmpty)
                headerText
              else
                LayoutBuilder(
                  builder: (context, constraints) {
                    final actionBar = Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: AppSpace.s8,
                      children: actions,
                    );
                    if (constraints.maxWidth < 260) {
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: AppSpace.s8,
                        children: [
                          headerText,
                          ActionBar(children: actions),
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      spacing: AppSpace.s12,
                      children: [
                        Expanded(child: headerText),
                        actionBar,
                      ],
                    );
                  },
                ),
              ?below,
            ],
          ),
        ),
      ],
    );
  }
}
