import 'dart:async';

import 'package:flutter/material.dart';
import 'package:forui/forui.dart';

import '../app/controller.dart';
import '../app/options.dart';
import 'progress.dart';
import 'app_icons.dart';
import 'scheme_page.dart';
import 'theme.dart';
import 'widgets.dart';

class AiSetupGuide extends StatefulWidget {
  const AiSetupGuide({
    super.key,
    required this.controller,
    required this.enablePrediction,
    this.accessibility,
    this.accessibilityBuilder,
    this.accessibilityDone = false,
    this.onOpenPlan,
  });

  final AppController controller;
  final VoidCallback? enablePrediction;
  final Widget? accessibility;
  final Widget Function(ValueChanged<bool> onEffectiveChanged)?
  accessibilityBuilder;
  final bool accessibilityDone;
  final VoidCallback? onOpenPlan;

  @override
  State<AiSetupGuide> createState() => _AiSetupGuideState();
}

class _AiSetupGuideState extends State<AiSetupGuide> {
  bool _expanded = true;
  bool _accessibilityEffective = false;

  void _handleAccessibilityEffective(bool effective) {
    if (_accessibilityEffective == effective || !mounted) return;
    setState(() => _accessibilityEffective = effective);
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.theme.colors;
    final typography = context.theme.typography.body;
    final palette = AppPalette.of(context);
    final muted = typography.xs.copyWith(color: colors.mutedForeground);
    final active =
        widget.controller.aiEntitlement?.active == true ||
        widget.controller.aiEntitlement?.hasBonusQuota == true;
    final prediction = widget.controller.cloudPredictionSettings?.enabled == true;
    final accessibilityWidget =
        widget.accessibilityBuilder?.call(_handleAccessibilityEffective) ??
        widget.accessibility;
    final hasAccessibility = accessibilityWidget != null;
    final accessibilityDone =
        widget.accessibilityDone || _accessibilityEffective;
    final completedCount =
        (active ? 1 : 0) +
        (prediction ? 1 : 0) +
        (hasAccessibility && accessibilityDone ? 1 : 0);
    final totalChecklistSteps = hasAccessibility ? 3 : 2;
    final ready = completedCount == totalChecklistSteps;

    Widget badge(int step, bool done) => Container(
      width: 20,
      height: 20,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: done ? palette.successBackground : colors.secondary,
        shape: BoxShape.circle,
        border: done ? null : Border.all(color: colors.border),
      ),
      child: done
          ? Icon(AppIcons.check, size: 12, color: palette.successForeground)
          : Text(
              '$step',
              style: typography.xs.copyWith(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: colors.mutedForeground,
              ),
            ),
    );

    Widget stepRow({
      required int step,
      required bool done,
      required String title,
      String? subtitle,
      Widget? trailing,
      Widget? extra,
    }) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        Padding(padding: const EdgeInsets.only(top: 1), child: badge(step, done)),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: 8,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2,
                      children: [
                        Text(
                          title,
                          style: typography.sm.copyWith(
                            fontWeight: FontWeight.w500,
                            color: done ? colors.mutedForeground : colors.foreground,
                          ),
                        ),
                        if (subtitle != null) Text(subtitle, style: muted),
                      ],
                    ),
                  ),
                  ?trailing,
                ],
              ),
              ?extra,
            ],
          ),
        ),
      ],
    );

    final shortcutCap = Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: colors.secondary,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        '⌃⌥A',
        style: typography.xs.copyWith(
          fontWeight: FontWeight.w600,
          color: colors.foreground,
        ),
      ),
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: EdgeInsets.all(widget.controller.isMobile ? 14 : 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _expanded = !_expanded),
                child: Row(
                  spacing: 8,
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            'AI 使用引导',
                            style: typography.sm.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: ready
                                  ? palette.successBackground
                                  : colors.secondary,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              ready
                                  ? '核心配置已就绪'
                                  : '已完成 $completedCount / $totalChecklistSteps',
                              style: typography.xs.copyWith(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: ready
                                    ? palette.successForeground
                                    : colors.mutedForeground,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      _expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                      size: 16,
                      color: colors.mutedForeground,
                    ),
                  ],
                ),
              ),
            ),
            if (_expanded) ...[
              Divider(height: 1, color: colors.border),
              stepRow(
                step: 1,
                done: active,
                title: active ? '已登录并开通 AI 服务' : '登录并开通 AI 服务',
                subtitle: active ? null : '登录后可免费开启 3 天试用体验',
                trailing: !active && widget.onOpenPlan != null
                    ? ActionButton(
                        widget.controller.accountUser == null ? '去登录' : '去开通',
                        compact: true,
                        onPress: widget.onOpenPlan,
                      )
                    : null,
              ),
              stepRow(
                step: 2,
                done: prediction,
                title: prediction ? '已开启云端联想' : '开启云端联想',
                subtitle: prediction
                    ? null
                    : widget.enablePrediction == null
                    ? '完成第 1 步登录后即可开启'
                    : '输入时自动获取上下文智能联想与纠错',
                trailing: !prediction && widget.enablePrediction != null
                    ? ActionButton(
                        '立即开启',
                        compact: true,
                        onPress: widget.enablePrediction,
                      )
                    : null,
              ),
              if (hasAccessibility)
                stepRow(
                  step: 3,
                  done: accessibilityDone,
                  title: accessibilityDone ? '已授予辅助功能权限' : '授予辅助功能权限',
                  subtitle: accessibilityDone
                      ? null
                      : '用于在浏览器、Electron 等应用中按 Tab 原地纠错和调用润色',
                  extra: accessibilityWidget,
                ),
              stepRow(
                step: hasAccessibility ? 4 : 3,
                done: false,
                title: '体验 AI 润色与翻译',
                extra: hasAccessibility
                    ? Wrap(
                        spacing: 5,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text('在下方或任意编辑器选中文字，按', style: muted),
                          shortcutCap,
                          Text('呼出 AI 润色与翻译。', style: muted),
                        ],
                      )
                    : Text(
                        '在下方或任意应用切换到 KeyTao 键盘，点击工具栏的 AI 按钮体验润色、翻译、边输边译与边输边润色。',
                        style: muted,
                      ),
              ),
              Divider(height: 1, color: colors.border),
              const FTextField(
                label: Text('练习输入'),
                hint: '在这里输入一句话，然后试用 AI 润色或翻译',
                maxLines: 2,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class OnboardingPage extends StatefulWidget {
  const OnboardingPage({
    super.key,
    required this.controller,
    required this.onFinished,
  });
  final AppController controller;
  final VoidCallback onFinished;
  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage>
    with WidgetsBindingObserver {
  int _index = 0;
  bool _completionAttempted = false;
  bool _finished = false;
  bool _retargetPending = false;
  Set<SetupStep> _detectedSteps = {};
  Timer? _iosAccessCheck;
  bool _checkingIosAccess = false;
  late final AppLifecycleListener _lifecycle;
  List<SetupStep> get _steps => widget.controller.setupSteps;
  bool _done(SetupStep step) => step.isComplete(widget.controller);
  int get _firstIncomplete => _steps.indexWhere((step) => !_done(step));
  int get _initialIndex {
    final first = _firstIncomplete;
    return first < 0 ? _steps.length - 1 : first;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _index = _initialIndex;
    _detectedSteps = _steps.where(_done).toSet();
    _retargetPending = widget.controller.busy;
    widget.controller.addListener(_onControllerChanged);
    _lifecycle = AppLifecycleListener(
      onResume: () {
        if (widget.controller.isMobile) return;
        _retargetPending = true;
        _retargetWhenIdle();
      },
    );
    widget.controller.setWindowTitle(_steps[_index].title);
    _checkCompletion();
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    widget.controller.setWindowTitle(_steps[_index].title);
  }

  @override
  void didUpdateWidget(covariant OnboardingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _index = _initialIndex;
      _detectedSteps = _steps.where(_done).toSet();
      _retargetPending = widget.controller.busy;
      _completionAttempted = false;
      _finished = false;
      _iosAccessCheck?.cancel();
      widget.controller.setWindowTitle(_steps[_index].title);
    }
    _checkCompletion();
  }

  void _onControllerChanged() {
    setState(() {});
    final c = widget.controller;
    if (c.isMobile && !c.busy) {
      final detected = _steps.where(_done).toSet();
      final advanced = detected.any((step) => !_detectedSteps.contains(step));
      _detectedSteps = detected;
      if (advanced && _index != _initialIndex) _move(_initialIndex);
    } else if (!c.isMobile && _retargetPending) {
      _retargetWhenIdle();
    }
    _checkCompletion();
  }

  void _retargetWhenIdle() {
    // The app owns refreshState; wait for its resume refresh (including any
    // refresh queued behind a running operation) before choosing the page.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_retargetPending || widget.controller.busy) return;
      _retargetPending = false;
      _move(_initialIndex);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _checkCompletion() {
    final c = widget.controller;
    if (!c.isMobile || _finished || c.busy) return;
    if (!c.setupReady) {
      _completionAttempted = false;
      return;
    }
    if (_completionAttempted) return;
    _completionAttempted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _finished || c != widget.controller) return;
      if (c.busy || !c.setupReady) {
        _completionAttempted = false;
        return;
      }
      _finish();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _finish() async {
    final c = widget.controller;
    final completed = c.onboardingCompleted || await c.finishOnboarding();
    if (!mounted || _finished || c != widget.controller) return;
    if (completed) {
      _finished = true;
      FocusScope.of(context).unfocus();
      widget.onFinished();
    } else if (_firstIncomplete >= 0) {
      _move(_firstIncomplete);
    }
  }

  void _onIosInputFocus(bool focused) {
    _iosAccessCheck?.cancel();
    if (!focused) return;
    _iosAccessCheck = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _checkIosAccess(),
    );
  }

  Future<void> _checkIosAccess() async {
    if (_checkingIosAccess) return;
    _checkingIosAccess = true;
    try {
      await widget.controller.refreshIosKeyboardStatus();
    } finally {
      _checkingIosAccess = false;
    }
  }

  void _move(int index) {
    FocusScope.of(context).unfocus();
    setState(() => _index = index);
    widget.controller.setWindowTitle(_steps[index].title);
  }

  Future<void> _next() async {
    final first = _firstIncomplete;
    if (first >= 0 && first < _index) {
      _move(first);
      return;
    }
    if (_index == _steps.length - 1) {
      await _finish();
    } else {
      _move(_index + 1);
    }
  }

  @override
  void dispose() {
    _iosAccessCheck?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _lifecycle.dispose();
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final steps = _steps;
    final step = steps[_index];
    final title = step == SetupStep.storage
        ? AppStrings.grantStorage
        : step.title;
    final description = switch (step) {
      SetupStep.enable =>
        c.isIos
            ? '${AppStrings.iosAddKeyboard}\n${AppStrings.iosChooseKeyboard}'
            : AppStrings.enableDescription,
      SetupStep.fullAccess =>
        '${AppStrings.iosEnableFullAccess}\n${AppStrings.iosFullAccessDescription}',
      SetupStep.select => AppStrings.selectDescription,
      SetupStep.storage => c.permissionDescription,
      SetupStep.install => AppStrings.installDescription,
      SetupStep.deploy => AppStrings.deployDescription,
      SetupStep.component => '安装 KeyTao 输入法组件后，重新检测安装状态。',
      SetupStep.finish =>
        c.setupReady ? '设置已就绪，点击完成开始使用 KeyTao。' : AppStrings.finishSetupFirst,
    };
    final errors = <String>{
      if (c.isMobile) ...[
        if (c.error?.isNotEmpty == true) c.error!,
      ] else ...[
        if (step == SetupStep.component && c.macosImeError != null)
          c.macosImeError!,
        if (step == SetupStep.install && c.installError != null)
          c.installError!,
      ],
    };
    final progress =
        (c.isMobile
            ? steps.where(_done).length
            : _index + (_done(step) ? 1 : 0)) /
        steps.length;
    final onboarding = FScaffold(
      scaffoldStyle: FScaffoldStyleDelta.delta(
        systemOverlayStyle: c.isAndroid ? AppSystemBars.styleOf(context) : null,
      ),
      childPad: false,
      child: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                key: ValueKey('setup-${step.name}'),
                padding: EdgeInsets.symmetric(
                  horizontal: MediaQuery.sizeOf(context).width >= 720 ? 32 : 16,
                  vertical: 24,
                ),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 24,
                      children: [
                        Row(
                          children: [
                            Image.asset(
                              logoAsset,
                              width: 44,
                              height: 44,
                              semanticLabel: 'KeyTao',
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    AppStrings.title,
                                    style: context.theme.typography.display.lg
                                        .copyWith(fontWeight: FontWeight.w600),
                                  ),
                                  Text(
                                    c.isIos
                                        ? AppStrings.iosOnboarding
                                        : c.isAndroid
                                        ? AppStrings.androidOnboarding
                                        : 'KeyTao ${c.info.appVersion}',
                                    style: context.theme.typography.body.xs,
                                  ),
                                ],
                              ),
                            ),
                            if (c.isAndroid)
                              FBadge(
                                child: Text(
                                  c.setupReady
                                      ? AppStrings.ready
                                      : AppStrings.needsSetup,
                                ),
                              ),
                          ],
                        ),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 8,
                          children: [
                            for (var i = 0; i < steps.length; i++)
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  spacing: 6,
                                  children: [
                                    FButton(
                                      key: ValueKey(
                                        'setup-nav-${steps[i].name}',
                                      ),
                                      variant: i == _index
                                          ? FButtonVariant.primary
                                          : FButtonVariant.outline,
                                      selected: i == _index,
                                      semanticsLabel:
                                          '${i + 1}. ${steps[i].title}，${_done(steps[i]) ? '已完成' : '待完成'}',
                                      onPress: () => _move(i),
                                      child: _done(steps[i])
                                          ? const Icon(
                                              AppIcons.check,
                                              size: 16,
                                            )
                                          : Text('${i + 1}'),
                                    ),
                                    Text(
                                      steps[i].title,
                                      textAlign: TextAlign.center,
                                      style: context.theme.typography.body.xs,
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                title,
                                style: context.theme.typography.display.xl2
                                    .copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                            Text('${_index + 1} / ${steps.length}'),
                          ],
                        ),
                        FDeterminateProgress(value: progress),
                        Section(
                          title: c.isMobile ? AppStrings.imeSettings : '设置状态',
                          children: [
                            Text(_done(step) ? '已完成' : '待完成'),
                            Text(description),
                            if (step == SetupStep.component &&
                                !_done(step)) ...[
                              ValueRow(
                                '输入法组件',
                                c.macosIme?.message ?? '未检测到 KeyTao 输入法组件',
                              ),
                              ActionRow(
                                children: [
                                  ActionButton(
                                    '下载安装包',
                                    primary: true,
                                    onPress: c.busy
                                        ? null
                                        : () =>
                                              c.open('$repositoryUrl/releases'),
                                  ),
                                ],
                              ),
                            ],
                            if (step == SetupStep.enable ||
                                step == SetupStep.fullAccess)
                              ActionRow(
                                children: [
                                  ActionButton(
                                    AppStrings.openSystemSettings,
                                    primary: true,
                                    onPress: c.busy
                                        ? null
                                        : c.openInputMethodSettings,
                                  ),
                                ],
                              ),
                            if (step == SetupStep.select)
                              ActionRow(
                                children: [
                                  ActionButton(
                                    AppStrings.chooseKeytao,
                                    primary: true,
                                    onPress:
                                        c.busy ||
                                            c.ime?['canShowPicker'] != true
                                        ? null
                                        : c.showInputMethodPicker,
                                  ),
                                ],
                              ),
                            if (step == SetupStep.storage)
                              ActionRow(
                                children: [
                                  ActionButton(
                                    AppStrings.authorizeStorage,
                                    primary: true,
                                    onPress: c.canOpenStorageSettings
                                        ? c.openStoragePermissionSettings
                                        : null,
                                  ),
                                ],
                              ),
                            if (step == SetupStep.fullAccess &&
                                c.iosKeyboardEnabled &&
                                !_done(step)) ...[
                              const Text(AppStrings.iosGlobe),
                              Focus(
                                onFocusChange: _onIosInputFocus,
                                child: FTextField(
                                  label: const Text(AppStrings.testInput),
                                  onSubmit: (_) => _checkIosAccess(),
                                ),
                              ),
                            ],
                            if (step == SetupStep.install) ...[
                              SchemeSelection(controller: c),
                              VersionPicker(controller: c),
                              ActionRow(
                                children: [
                                  ActionButton(
                                    c.installButtonTitle,
                                    primary: true,
                                    onPress: c.canInstallDuringSetup
                                        ? c.install
                                        : null,
                                  ),
                                ],
                              ),
                            ],
                            if (step == SetupStep.deploy)
                              ActionRow(
                                children: [
                                  ActionButton(
                                    AppStrings.deployScheme,
                                    primary: true,
                                    onPress: c.canDeploy ? c.deploy : null,
                                  ),
                                ],
                              ),
                            if (c.isAndroid && c.imeMessage?.isNotEmpty == true)
                              StatusMessage(c.imeMessage!),
                            if (c.isAndroid &&
                                (c.storage?['message'] as String?)
                                        ?.isNotEmpty ==
                                    true)
                              StatusMessage(c.storage!['message'] as String),
                            for (final error in errors) ErrorMessage(error),
                            if (c.checkingStorage)
                              InstallProgressView(
                                active: true,
                                progress: c.installProgress,
                                fraction: c.installFraction,
                                message: c.progress,
                              ),
                            if (step == SetupStep.install ||
                                step == SetupStep.deploy) ...[
                              if (c.isInstalling)
                                InstallProgressView(
                                  active: true,
                                  progress: c.installProgress,
                                  fraction: c.installFraction,
                                  message: c.progress,
                                ),
                              if (c.deploySteps.isNotEmpty)
                                DeploySteps(controller: c),
                              if (c.operationLogCount > 0)
                                ActionRow(
                                  children: [OperationLogButton(controller: c)],
                                ),
                            ],
                            ActionRow(
                              children: [
                                ActionButton(
                                  AppStrings.recheck,
                                  icon: AppIcons.refresh,
                                  onPress: c.busy ? null : c.refreshState,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: MediaQuery.sizeOf(context).width >= 720 ? 32 : 16,
                vertical: 24,
              ),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      ActionButton(
                        '返回',
                        onPress: _index == 0 || c.busy
                            ? null
                            : () => _move(_index - 1),
                      ),
                      const SizedBox(width: 8),
                      ActionButton(
                        _index == steps.length - 1 ? '完成' : '继续',
                        primary: true,
                        onPress:
                            !c.busy &&
                                (_done(step) ||
                                    (_firstIncomplete >= 0 &&
                                        _firstIncomplete < _index))
                            ? _next
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return c.isAndroid ? AppSystemBars(child: onboarding) : onboarding;
  }
}
