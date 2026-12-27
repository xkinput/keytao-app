import 'dart:async';

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/options.dart';
import '../../components/components.dart';
import '../../widgets.dart' show AppSystemBars;
import 'setup_parts.dart';
import 'setup_step_body.dart';

export 'ai_setup_guide.dart';

/// The first launch on macOS, Android and iOS: it stands in for the shell
/// until the input method works.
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
  late final AppLifecycleListener _lifecycle;
  final _open = GlobalKey();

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

  void _move(int index) {
    FocusScope.of(context).unfocus();
    setState(() => _index = index);
    widget.controller.setWindowTitle(_steps[index].title);
    // A small screen may hold the opened step below its edge.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final open = _open.currentContext;
      if (open == null || !open.mounted) return;
      for (final edge in const [
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      ]) {
        unawaited(Scrollable.ensureVisible(open, alignmentPolicy: edge));
      }
    });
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
    WidgetsBinding.instance.removeObserver(this);
    _lifecycle.dispose();
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final compact = WidthClass.of(context) == WidthClass.compact;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return AppSystemBars(
      child: IconTheme(
        data: context.theme.style.iconStyle,
        child: DefaultTextStyle.merge(
          style: AppType.body.copyWith(color: AppPalette.of(context).ink),
          child: AmbientGround(
            child: Padding(
              padding: EdgeInsets.only(bottom: keyboard),
              child: SafeArea(child: compact ? _list(context) : _panel()),
            ),
          ),
        ),
      ),
    );
  }

  /// A phone: every step in one list, the open one with its work.
  Widget _list(BuildContext context) {
    final steps = _steps;
    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(AppSpace.s16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s24,
              children: [
                AppCard(
                  look: CardLook.hero,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: AppSpace.s8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: AppSpace.s24,
                        children: [
                          SetupBrand(widget.controller, stacked: true),
                          SetupProgress(_index + 1, steps.length),
                        ],
                      ),
                    ),
                  ],
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpace.s16,
                    vertical: AppSpace.s4,
                  ),
                  decoration: AppDecoration(
                    color: AppPalette.of(context).surfaceFill,
                    border: AppPalette.of(context).line,
                    highlight: AppPalette.of(context).highlight,
                    radius: AppRadius.lg,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < steps.length; i++) _listStep(i),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpace.s16,
            AppSpace.s8,
            AppSpace.s16,
            AppSpace.s16,
          ),
          child: Row(
            spacing: AppSpace.s8,
            children: [
              for (final button in _footer(true)) Expanded(child: button),
            ],
          ),
        ),
      ],
    );
  }

  Widget _listStep(int i) {
    final open = i == _index, last = i == _steps.length - 1;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _navigation(
              i,
              (context) => ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 64),
                child: Row(
                  spacing: AppSpace.s16,
                  children: [
                    SetupDot(i + 1, done: _done(_steps[i]), current: open),
                    Expanded(
                      child: Text(
                        open ? setupStepTitle(_steps[i]) : _steps[i].title,
                        style: open ? AppType.title : AppType.large,
                      ),
                    ),
                    Text(
                      _state(i),
                      style: AppType.caption.copyWith(
                        color: AppPalette.of(context).muted,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (open)
              Padding(
                key: _open,
                padding: const EdgeInsets.only(
                  left: AppSpace.s48,
                  bottom: AppSpace.s16,
                ),
                child: _body(),
              ),
          ],
        ),
        // From this mark to the next one.
        if (!last)
          Positioned(
            left: 15,
            top: 52,
            bottom: -12,
            width: 2,
            child: Builder(
              builder: (context) =>
                  ColoredBox(color: AppPalette.of(context).line),
            ),
          ),
      ],
    );
  }

  /// From 600: the steps stay at the left, the work at the right.
  Widget _panel() => LayoutBuilder(
    builder: (context, box) {
      final wide = WidthClass.of(context) >= WidthClass.expanded;
      final palette = AppPalette.of(context);
      final side = wide ? 288.0 : 208.0;
      final inset = wide ? AppSpace.s32 : AppSpace.s24;
      final step = _steps[_index];
      final body = _body();
      final header = Row(
        spacing: AppSpace.s12,
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: Text(
                setupStepTitle(step),
                style: wide ? AppType.page : AppType.pagePhone,
              ),
            ),
          ),
          StatusDot(
            _state(_index),
            tone: _done(step) ? Tone.success : Tone.warning,
          ),
        ],
      );
      return SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight),
          child: Center(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 960),
              margin: const EdgeInsets.all(AppSpace.s24),
              decoration: AppDecoration(
                color: palette.surfaceFill,
                border: palette.line,
                highlight: palette.highlight,
                radius: AppRadius.xl,
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(
                  AppRadius.xl - AppDecoration.borderWidth,
                ),
                child: Stack(
                  children: [
                    Container(
                      constraints: BoxConstraints(
                        // The steps at the left grow with the text.
                        minHeight: MediaQuery.textScalerOf(context).scale(480),
                      ),
                      padding: EdgeInsets.fromLTRB(
                        side + inset,
                        inset,
                        inset,
                        inset,
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: AppSpace.s24,
                        children: [
                          // What is ready stands in the middle.
                          if (step == SetupStep.finish) ...[
                            header,
                            body,
                          ] else
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: AppSpace.s24,
                              children: [header, body],
                            ),
                          ActionBar(
                            alignment: WrapAlignment.end,
                            children: _footer(false),
                          ),
                        ],
                      ),
                    ),
                    Positioned(
                      left: 0,
                      top: 0,
                      bottom: 0,
                      width: side,
                      child: _side(wide),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _side(bool wide) {
    final palette = AppPalette.of(context);
    final steps = _steps;
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: wide ? AppSpace.s24 : AppSpace.s16,
        vertical: wide ? AppSpace.s32 : AppSpace.s24,
      ),
      foregroundDecoration: BoxDecoration(
        border: Border(right: BorderSide(color: palette.line)),
      ),
      decoration: AppDecoration(
        color: palette.heroGround,
        glows: palette.heroGlows,
      ),
      child: PaletteScope(
        palette: palette.onTint,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SetupBrand(widget.controller),
            const SizedBox(height: AppSpace.s32),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s4,
              children: [
                for (var i = 0; i < steps.length; i++)
                  _navigation(
                    i,
                    (context) => Container(
                      constraints: const BoxConstraints(minHeight: 48),
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpace.s8,
                      ),
                      decoration: AppDecoration(
                        color: i == _index ? AppPalette.of(context).tint : null,
                        radius: AppRadius.md,
                      ),
                      child: Row(
                        spacing: AppSpace.s12,
                        children: [
                          SetupDot(
                            i + 1,
                            done: _done(steps[i]),
                            current: i == _index,
                          ),
                          Expanded(
                            child: Text(
                              steps[i].title,
                              style: i == _index
                                  ? AppType.strong
                                  : AppType.body,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
            const Spacer(),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpace.s8),
              child: SetupProgress(_index + 1, steps.length),
            ),
          ],
        ),
      ),
    );
  }

  String _state(int i) => _done(_steps[i]) ? '已完成' : '待完成';

  Widget _navigation(int i, WidgetBuilder builder) => Pressable(
    key: ValueKey('setup-nav-${_steps[i].name}'),
    label: '${i + 1}. ${_steps[i].title}，${_state(i)}',
    selected: i == _index,
    bounce: false,
    radius: AppRadius.md,
    onPress: () => _move(i),
    builder: (context, _) => builder(context),
  );

  Widget _body() {
    final step = _steps[_index];
    return SetupStepBody(
      key: ValueKey('setup-${step.name}'),
      controller: widget.controller,
      step: step,
    );
  }

  List<Widget> _footer(bool block) {
    final c = widget.controller;
    final step = _steps[_index];
    final first = _firstIncomplete;
    return [
      AppButton(
        '返回',
        block: block,
        onPress: _index == 0 || c.busy ? null : () => _move(_index - 1),
      ),
      AppButton(
        _index == _steps.length - 1 ? '完成' : '继续',
        block: block,
        rank: _done(step) ? ButtonRank.primary : ButtonRank.secondary,
        onPress: !c.busy && (_done(step) || first >= 0 && first < _index)
            ? _next
            : null,
      ),
    ];
  }
}
