import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:forui/forui.dart';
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
    this.autoCollapseWhenReady = false,
  });

  final AppController controller;
  final VoidCallback? enablePrediction;
  final AiAccessibilityStep? accessibility;
  final Widget Function(ValueChanged<bool> onEffectiveChanged)?
  accessibilityBuilder;
  final VoidCallback? onOpenPlan;
  final bool autoCollapseWhenReady;

  @override
  State<AiSetupGuide> createState() => _AiSetupGuideState();
}

class _AiSetupGuideState extends State<AiSetupGuide> {
  final _practice = TextEditingController();
  bool _accessibilityEffective = false;
  late bool _wasReady = _doneCount == _count;

  /// Closed for those who are done. When [AiSetupGuide.autoCollapseWhenReady]
  /// is false it never closes by itself: the last step is the one to try then.
  late bool _expanded = !_wasReady;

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

  void _syncReadyCollapse() {
    final ready = _doneCount == _count;
    if (widget.autoCollapseWhenReady && ready != _wasReady) {
      _expanded = !ready;
    }
    _wasReady = ready;
  }

  @override
  void didUpdateWidget(covariant AiSetupGuide oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncReadyCollapse();
  }

  void _handleAccessibilityEffective(bool effective) {
    if (_accessibilityEffective == effective || !mounted) return;
    setState(() {
      _accessibilityEffective = effective;
      _syncReadyCollapse();
    });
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
    final density = AppDensity.of(context);
    final headerMinHeight = context.platformVariant == FPlatformVariant.android
        ? 48.0
        : density.control;

    return AppCard(
      children: [
        Pressable(
          label: '$_title，$state',
          expanded: _expanded,
          radius: density.controlRadius,
          bounce: false,
          onPress: () => setState(() => _expanded = !_expanded),
          builder: (context, _) => ConstrainedBox(
            constraints: BoxConstraints(minHeight: headerMinHeight),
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
            _GuideGrid(
              setupSteps: setupSteps,
              tryStep: tryStep,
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
      descriptionWidget: _hasAccessibility
          ? Text.rich(
              TextSpan(
                text: '在下方或任意编辑器选中文字，按 ',
                children: [
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: SizedBox(
                      height: MediaQuery.textScalerOf(context).scale(16.5),
                      child: DecoratedBox(
                        decoration: AppDecoration(
                          color: palette.control,
                          radius: AppRadius.xs,
                        ),
                        child: const Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: AppSpace.s4,
                          ),
                          child: OverflowBox(
                            minHeight: 0,
                            maxHeight: double.infinity,
                            fit: OverflowBoxFit.deferToChild,
                            child: Text('⌃⌥A', style: AppType.body),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const TextSpan(text: ' 呼出 AI 润色与翻译。'),
                ],
              ),
              style: muted,
            )
          : Text(
              c.isMobile
                  ? '在下方或任意应用切换到 KeyTao 键盘，点击工具栏的 AI 按钮体验润色、翻译、边输边译与边输边润色。'
                  : '在下方输入一句话，右键状态栏输入法图标，选择「AI 润色与翻译」。',
              style: muted,
            ),
      below: AppTextField(
        label: '练习输入',
        hideLabel: true,
        controller: _practice,
        lines: 2,
        placeholder: '在这里输入一句话，然后试用 AI 润色或翻译',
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
    this.descriptionWidget,
    this.actions = const [],
    this.below,
  });

  final int number;
  final bool done;
  final String title;
  final Widget? badge;
  final String? description;
  final Widget? descriptionWidget;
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
        if (descriptionWidget case final widget?)
          widget
        else if (description case final text?)
          Text(text, style: AppType.body.copyWith(color: palette.muted)),
      ],
    );

    final badgeCircle = Container(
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
    );

    if (actions.isEmpty) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: AppSpace.s12,
        children: [
          badgeCircle,
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [headerText, ?below],
            ),
          ),
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final mainWidth = constraints.maxWidth - 20 - AppSpace.s12;
        if (mainWidth < 260) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s12,
            children: [
              badgeCircle,
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s8,
                  children: [
                    headerText,
                    ActionBar(children: actions),
                    ?below,
                  ],
                ),
              ),
            ],
          );
        }

        final actionBar = Row(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s8,
          children: actions,
        );
        final stretched = Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s12,
          children: [
            Align(
              alignment: AlignmentDirectional.topStart,
              child: badgeCircle,
            ),
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: below == null
                    ? headerText
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: AppSpace.s8,
                        children: [headerText, below!],
                      ),
              ),
            ),
            Center(child: actionBar),
          ],
        );

        return constraints.hasBoundedHeight
            ? stretched
            : IntrinsicHeight(child: stretched);
      },
    );
  }
}

/// Two-column guide layout matching CSS `grid-template-columns: 7fr 5fr` with
/// left-column rows stretching evenly to fill the height of the right column.
class _GuideGrid extends MultiChildRenderObjectWidget {
  _GuideGrid({
    required List<Widget> setupSteps,
    required Widget tryStep,
  }) : super(children: [...setupSteps, tryStep]);

  @override
  _RenderGuideGrid createRenderObject(BuildContext context) =>
      _RenderGuideGrid();
}

class _GuideGridParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderGuideGrid extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _GuideGridParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _GuideGridParentData> {
  static const _columnGap = AppSpace.s48;
  static const _rowGap = AppSpace.s16;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _GuideGridParentData) {
      child.parentData = _GuideGridParentData();
    }
  }

  (double, double) _columnWidths(double maxWidth) {
    final available = math.max(0.0, maxWidth - _columnGap);
    final left = available * 7 / 12;
    return (left, available - left);
  }

  @override
  void performLayout() {
    final tryChild = lastChild;
    if (tryChild == null) {
      size = constraints.smallest;
      return;
    }

    final (leftWidth, rightWidth) = _columnWidths(constraints.maxWidth);
    tryChild.layout(
      BoxConstraints(minWidth: rightWidth, maxWidth: rightWidth),
      parentUsesSize: true,
    );
    final rightHeight = tryChild.size.height;

    final leftChildren = <RenderBox>[];
    var child = firstChild;
    while (child != null && child != tryChild) {
      leftChildren.add(child);
      child = childAfter(child);
    }

    final naturalHeights = <double>[];
    var leftTotal = 0.0;
    for (var i = 0; i < leftChildren.length; i++) {
      final left = leftChildren[i];
      left.layout(
        BoxConstraints(minWidth: leftWidth, maxWidth: leftWidth),
        parentUsesSize: true,
      );
      naturalHeights.add(left.size.height);
      leftTotal += left.size.height;
      if (i > 0) leftTotal += _rowGap;
    }

    if (leftChildren.isNotEmpty && rightHeight > leftTotal) {
      final extra = (rightHeight - leftTotal) / leftChildren.length;
      leftTotal = 0.0;
      for (var i = 0; i < leftChildren.length; i++) {
        final left = leftChildren[i];
        final targetHeight = naturalHeights[i] + extra;
        left.layout(
          BoxConstraints.tightFor(width: leftWidth, height: targetHeight),
          parentUsesSize: true,
        );
        leftTotal += left.size.height;
        if (i > 0) leftTotal += _rowGap;
      }
    }

    var y = 0.0;
    for (var i = 0; i < leftChildren.length; i++) {
      final left = leftChildren[i];
      (left.parentData! as _GuideGridParentData).offset = Offset(0, y);
      y += left.size.height + _rowGap;
    }
    (tryChild.parentData! as _GuideGridParentData).offset = Offset(
      leftWidth + _columnGap,
      0,
    );

    size = constraints.constrain(
      Size(constraints.maxWidth, math.max(rightHeight, leftTotal)),
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
