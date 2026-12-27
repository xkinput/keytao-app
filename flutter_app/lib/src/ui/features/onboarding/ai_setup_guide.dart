import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// AI 使用引导 on the AI page: what is left to do before the AI works, and a
/// field to try it in.
class AiSetupGuide extends StatefulWidget {
  const AiSetupGuide({
    super.key,
    required this.controller,
    required this.enablePrediction,
    this.accessibilityBuilder,
    this.onOpenPlan,
  });

  final AppController controller;
  final VoidCallback? enablePrediction;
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
  bool get _hasAccessibility => widget.accessibilityBuilder != null;
  int get _count => _hasAccessibility ? 3 : 2;
  int get _doneCount => [
    _active,
    _prediction,
    _hasAccessibility && _accessibilityEffective,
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
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s16,
            children: _steps(context),
          ),
      ],
    );
  }

  static const _title = 'AI 使用引导';

  List<Widget> _steps(BuildContext context) {
    final c = widget.controller;
    final palette = AppPalette.of(context);
    final muted = AppType.body.copyWith(color: palette.muted);
    return [
      _Step(
        1,
        done: _active,
        title: _active ? '已登录并开通 AI 服务' : '登录并开通 AI 服务',
        description: _active ? null : '登录后可免费开启 3 天试用体验',
        action: _active || widget.onOpenPlan == null
            ? null
            : AppButton(
                c.accountUser == null ? '去登录' : '去开通',
                onPress: widget.onOpenPlan,
              ),
      ),
      _Step(
        2,
        done: _prediction,
        title: _prediction ? '已开启云端联想' : '开启云端联想',
        description: _prediction
            ? null
            : widget.enablePrediction == null
            ? '完成第 1 步登录后即可开启'
            : '输入时自动获取上下文智能联想与纠错',
        action: _prediction || widget.enablePrediction == null
            ? null
            : AppButton('立即开启', onPress: widget.enablePrediction),
      ),
      if (widget.accessibilityBuilder case final builder?)
        _Step(
          3,
          done: _accessibilityEffective,
          title: _accessibilityEffective ? '已授予辅助功能权限' : '授予辅助功能权限',
          description: _accessibilityEffective
              ? null
              : '用于在浏览器、Electron 等应用中按 Tab 原地纠错和调用润色',
          below: builder(_handleAccessibilityEffective),
        ),
      _Step(
        _count + 1,
        title: '体验 AI 润色与翻译',
        below: Column(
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
              controller: _practice,
              lines: 2,
              placeholder: '在这里输入一句话，然后试用 AI 润色或翻译',
            ),
          ],
        ),
      ),
    ];
  }
}

class _Step extends StatelessWidget {
  const _Step(
    this.number, {
    this.done = false,
    required this.title,
    this.description,
    this.action,
    this.below,
  });
  final int number;
  final bool done;
  final String title;
  final String? description;
  final Widget? action, below;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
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
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: AppSpace.s8,
            children: [
              Row(
                spacing: AppSpace.s12,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: AppType.strong),
                        if (description case final description?)
                          Text(
                            description,
                            style: AppType.body.copyWith(color: palette.muted),
                          ),
                      ],
                    ),
                  ),
                  ?action,
                ],
              ),
              ?below,
            ],
          ),
        ),
      ],
    );
  }
}
