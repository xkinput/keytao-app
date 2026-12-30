import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/fields.dart' show paintBar;
import 'showcase_scenes.dart';
import 'showcase_specs.dart';

/// Interactive AI feature showcase: feature list, fixed-height stage drawn
/// with the active input theme, step controls, and usage copy.
class AiFeatureShowcase extends StatefulWidget {
  const AiFeatureShowcase({super.key, required this.controller});

  final AppController controller;

  @override
  State<AiFeatureShowcase> createState() => _AiFeatureShowcaseState();
}

class _AiFeatureShowcaseState extends State<AiFeatureShowcase>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  /// Wait duration per step before advancing to the next step.
  static const _stepDuration = Duration(milliseconds: 1500);

  /// Step progress bar fill duration, matching `ai-fill 1.5s linear`.
  static const _fillDuration = Duration(milliseconds: 1500);

  late final AnimationController _fillAnim = AnimationController(
    vsync: this,
    duration: _fillDuration,
  );
  final _stageKey = GlobalKey();
  final _playingNotifier = ValueNotifier<bool>(false);

  Timer? _stepTimer;
  ScrollPosition? _scrollPosition;
  ValueListenable<bool>? _pageSettled;
  bool _visibilityScheduled = false;

  int _featureIndex = 0;
  int _stepIndex = 0;
  bool _paused = false;
  bool _userPickedStep = false;

  bool _tickersEnabled = true;
  bool _routeCurrent = true;
  bool _reducedMotion = false;
  bool _appActive = true;
  bool _onScreen = false;

  bool _initialized = false;

  bool get _isPageSettled => _pageSettled?.value ?? true;

  List<ShowcaseFeatureSpec> get _features => showcaseFeaturesFor(
    widget.controller.info.platform,
    aiAssistantHotkey: widget.controller.desktopAiAssistantHotkey,
    aiLiveTranslateHotkey: widget.controller.desktopAiLiveTranslateHotkey,
    aiLivePolishHotkey: widget.controller.desktopAiLivePolishHotkey,
  );

  ShowcaseFeatureSpec get _activeFeature {
    final list = _features;
    return list[_featureIndex.clamp(0, list.length - 1)];
  }

  int get _stepCount => _activeFeature.stepLabels.length;
  int get _finalStep => _stepCount - 1;

  bool get _canPlay =>
      !_paused &&
      !_reducedMotion &&
      _tickersEnabled &&
      _routeCurrent &&
      _appActive &&
      _isPageSettled &&
      _onScreen;

  /// Exposed for white-box verification of timer/ticker shutdown in tests.
  @visibleForTesting
  bool get hasActiveTimer => _stepTimer?.isActive ?? false;

  @visibleForTesting
  bool get hasRunningAnimation => _fillAnim.isAnimating;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _appActive = lifecycle == null || lifecycle == AppLifecycleState.resumed;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = AppMotion.reduced(context);
    final tickers = TickerMode.valuesOf(context).enabled;
    final routeCurrent = ModalRoute.isCurrentOf(context) ?? true;
    final position = Scrollable.maybeOf(context)?.position;
    final settled = PageVisibilityScope.settledOf(context);

    if (position != _scrollPosition) {
      _scrollPosition?.removeListener(_checkVisibility);
      _scrollPosition = position;
      _scrollPosition?.addListener(_checkVisibility);
    }
    if (!identical(settled, _pageSettled)) {
      _pageSettled?.removeListener(_onPageSettledChanged);
      _pageSettled = settled;
      _pageSettled?.addListener(_onPageSettledChanged);
    }

    final reducedChanged = reduced != _reducedMotion;
    _reducedMotion = reduced;
    _tickersEnabled = tickers;
    _routeCurrent = routeCurrent;

    if (!_initialized) {
      _initialized = true;
      if (_reducedMotion) _stepIndex = _finalStep;
    } else if (reducedChanged && _reducedMotion && !_userPickedStep) {
      _stepIndex = _finalStep;
    }

    _syncPlayback();
    if (_isPageSettled) _scheduleVisibilityCheck();
  }

  void _onPageSettledChanged() {
    if (!mounted) return;
    if (!_isPageSettled) {
      _syncPlayback();
      return;
    }
    _scheduleVisibilityCheck();
  }

  @override
  void didUpdateWidget(AiFeatureShowcase old) {
    super.didUpdateWidget(old);
    if (old.controller.info.platform != widget.controller.info.platform) {
      _featureIndex = 0;
      _stepIndex = _reducedMotion ? _finalStep : 0;
      _userPickedStep = false;
      _syncPlayback(restart: true);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == _appActive) return;
    _appActive = active;
    _syncPlayback();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _stopPlayback();
    _playingNotifier.dispose();
    _pageSettled?.removeListener(_onPageSettledChanged);
    _scrollPosition?.removeListener(_checkVisibility);
    WidgetsBinding.instance.removeObserver(this);
    _fillAnim.dispose();
    super.dispose();
  }

  void _scheduleVisibilityCheck() {
    if (!_isPageSettled || _visibilityScheduled) return;
    _visibilityScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityScheduled = false;
      if (mounted && _isPageSettled) _checkVisibility();
    });
  }

  void _checkVisibility() {
    if (!_isPageSettled) return;
    final visible = _computeOnScreen();
    _onScreen = visible;
    _syncPlayback();
  }

  bool _computeOnScreen() {
    if (!mounted) return false;
    final stageBox = _stageKey.currentContext?.findRenderObject();
    if (stageBox is! RenderBox || !stageBox.attached || !stageBox.hasSize) {
      return false;
    }
    final size = stageBox.size;
    if (size.isEmpty) return false;

    final windowSize = MediaQuery.sizeOf(context);
    final globalRect = Rect.fromPoints(
      stageBox.localToGlobal(Offset.zero),
      stageBox.localToGlobal(size.bottomRight(Offset.zero)),
    );
    var visibleRect = globalRect.intersect(Offset.zero & windowSize);
    if (visibleRect.isEmpty) return false;

    final scrollable = Scrollable.maybeOf(context);
    final scrollBox = scrollable?.context.findRenderObject();
    if (scrollBox is RenderBox && scrollBox.attached && scrollBox.hasSize) {
      final scrollRect = Rect.fromPoints(
        scrollBox.localToGlobal(Offset.zero),
        scrollBox.localToGlobal(scrollBox.size.bottomRight(Offset.zero)),
      );
      visibleRect = visibleRect.intersect(scrollRect);
    }
    if (visibleRect.isEmpty) return false;
    final requiredHeight = math.min(size.height, 200.0) - 0.5;
    return visibleRect.width > 0 && visibleRect.height >= requiredHeight;
  }

  void _stopPlayback() {
    _stepTimer?.cancel();
    _stepTimer = null;
    if (_fillAnim.isAnimating) _fillAnim.stop();
  }

  void _syncPlayback({bool restart = false}) {
    final play = _canPlay;
    if (_playingNotifier.value != play) {
      _playingNotifier.value = play;
    }
    if (!play) {
      _stopPlayback();
      _fillAnim.value = 1;
      return;
    }
    if (!restart && (_stepTimer?.isActive ?? false)) return;
    _stopPlayback();
    _fillAnim.forward(from: 0);
    _stepTimer = Timer(_stepDuration, _onStepTimer);
  }

  void _onStepTimer() {
    _stepTimer = null;
    if (!mounted || !_canPlay) {
      _stopPlayback();
      return;
    }
    setState(() => _stepIndex = (_stepIndex + 1) % _stepCount);
    _syncPlayback(restart: true);
  }

  void _selectFeature(int index) {
    final next = index.clamp(0, _features.length - 1);
    if (next == _featureIndex) return;
    setState(() {
      _featureIndex = next;
      _userPickedStep = false;
      _stepIndex = _reducedMotion ? _finalStep : 0;
    });
    _syncPlayback(restart: true);
  }

  void _selectStep(int index) {
    final next = index.clamp(0, _stepCount - 1);
    setState(() {
      _paused = true;
      _userPickedStep = true;
      _stepIndex = next;
    });
    _syncPlayback();
  }

  void _togglePlay() {
    setState(() {
      if (_canPlay) {
        _paused = true;
        _userPickedStep = true;
      } else if (_reducedMotion) {
        _paused = true;
        _userPickedStep = true;
        _stepIndex = (_stepIndex + 1) % _stepCount;
      } else {
        _paused = false;
        _userPickedStep = false;
        _stepIndex = (_stepIndex + 1) % _stepCount;
      }
    });
    _syncPlayback(restart: true);
  }

  @override
  Widget build(BuildContext context) {
    // Re-check visibility if window dimensions changed.
    MediaQuery.sizeOf(context);
    _scheduleVisibilityCheck();
    return VisibleListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) => _buildSection(context),
    );
  }

  Widget _buildSection(BuildContext context) {
    final features = _features;
    final featureIndex = _featureIndex.clamp(0, features.length - 1);
    final feature = features[featureIndex];
    final step = _stepIndex.clamp(0, feature.stepLabels.length - 1);
    final isMobile = widget.controller.isMobile;

    return PageSection(
      key: const ValueKey('ai-feature-showcase'),
      title: 'AI 功能介绍与动态演示',
      children: [
        PageColumns(
          flex: const [5, 7],
          children: [
            _FeatureRadioList(
              features: features,
              selectedIndex: featureIndex,
              showSummary: !isMobile,
              onChanged: _selectFeature,
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              spacing: AppSpace.s12,
              children: [
                _buildStage(
                  context,
                  feature: feature,
                  step: step,
                  isMobile: isMobile,
                ),
                ValueListenableBuilder<bool>(
                  valueListenable: _playingNotifier,
                  builder: (context, playing, _) => _StepFlowBar(
                    features: features,
                    activeFeatureIndex: featureIndex,
                    activeStep: step,
                    playing: playing,
                    fillAnimation: _fillAnim,
                    onSelectStep: _selectStep,
                  ),
                ),
                _DescriptionStack(
                  features: features,
                  activeIndex: featureIndex,
                  showSummary: isMobile,
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildStage(
    BuildContext context, {
    required ShowcaseFeatureSpec feature,
    required int step,
    required bool isMobile,
  }) {
    final loading = widget.controller.startupStatus != null;
    final palette = AppPalette.of(context);
    final rawTheme = loading
        ? null
        : ShowcaseThemeTokens.resolveRaw(context, widget.controller);
    final tokens = ShowcaseThemeTokens.fromResolved(
      rawTheme,
      palette: palette,
      userRoot: widget.controller.info.userRoot,
      devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
    );

    final controls = [
      ValueListenableBuilder<bool>(
        valueListenable: _playingNotifier,
        builder: (context, playing, _) => AppIconButton(
          playing ? AppIcons.playerStop : AppIcons.playerPlay,
          key: const ValueKey('ai-demo-play-toggle'),
          label: playing ? '暂停演示' : '播放下一步',
          onPress: _togglePlay,
        ),
      ),
    ];

    final stageBody = loading
        ? null
        : Semantics(
            container: true,
            label: feature.stepAnnouncement(step),
            child: ExcludeSemantics(
              child: ValueListenableBuilder<bool>(
                valueListenable: _playingNotifier,
                builder: (context, playing, _) => ShowcaseDemoScene(
                  controller: widget.controller,
                  spec: feature,
                  step: step,
                  tokens: tokens,
                  animate: playing,
                ),
              ),
            ),
          );

    return KeyedSubtree(
      key: _stageKey,
      child: isMobile
          ? PreviewStage.keyboard(
              label: feature.title,
              loading: loading,
              controls: controls,
              child: stageBody,
            )
          : PreviewStage.candidate(
              label: feature.title,
              loading: loading,
              controls: controls,
              child: stageBody,
            ),
    );
  }
}

/// Feature list (`.ai-feats`): 1 column at >= 840 px (`minHeight: 72`),
/// 2 columns below 840 px (`minHeight: 64`).
class _FeatureRadioList extends StatelessWidget {
  const _FeatureRadioList({
    required this.features,
    required this.selectedIndex,
    required this.showSummary,
    required this.onChanged,
  });

  final List<ShowcaseFeatureSpec> features;
  final int selectedIndex;
  final bool showSummary;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final wide = WidthClass.of(context) >= WidthClass.expanded;
    final minHeight = wide ? 72.0 : 64.0;
    Widget item(int index) => _FeatureRadioButton(
      key: ValueKey('ai-feature-card-${features[index].id}'),
      spec: features[index],
      value: index,
      selected: index == selectedIndex,
      showSummary: showSummary,
      minHeight: minHeight,
    );

    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: 'AI 功能',
      child: RadioGroup<int>(
        groupValue: selectedIndex,
        onChanged: (next) {
          if (next != null) onChanged(next);
        },
        child: wide
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s8,
                children: [for (var i = 0; i < features.length; i++) item(i)],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s8,
                children: [
                  for (var i = 0; i < features.length; i += 2)
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: AppSpace.s8,
                        children: [
                          Expanded(child: item(i)),
                          Expanded(
                            child: i + 1 < features.length
                                ? item(i + 1)
                                : const SizedBox.shrink(),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}

class _FeatureRadioButton extends StatefulWidget {
  const _FeatureRadioButton({
    super.key,
    required this.spec,
    required this.value,
    required this.selected,
    required this.showSummary,
    required this.minHeight,
  });

  final ShowcaseFeatureSpec spec;
  final int value;
  final bool selected;
  final bool showSummary;
  final double minHeight;

  @override
  State<_FeatureRadioButton> createState() => _FeatureRadioButtonState();
}

class _FeatureRadioButtonState extends State<_FeatureRadioButton>
    with RadioClient<int> {
  @override
  final focusNode = FocusNode(debugLabel: 'ShowcaseFeature');
  @override
  bool get tristate => false;
  @override
  int get radioValue => widget.value;
  @override
  bool get enabled => true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    registry = RadioGroup.maybeOf<int>(context);
  }

  @override
  void dispose() {
    registry = null;
    focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final spec = widget.spec;
    final selected = widget.selected;
    final label = widget.showSummary
        ? '${spec.title}，${spec.summary}'
        : spec.title;

    return Pressable(
      label: label,
      button: false,
      bounce: false,
      checked: selected,
      exclusive: true,
      radius: AppRadius.md,
      focusNode: focusNode,
      onPress: () {
        if (!selected) registry?.onChanged(widget.value);
      },
      builder: (context, state) {
        final hovered = state == PressState.hovered;
        final mutedColor = selected ? palette.onTint.muted : palette.muted;
        return AnimatedContainer(
          duration: AppMotion.of(context, AppMotion.fast),
          curve: AppMotion.ease,
          constraints: BoxConstraints(minHeight: widget.minHeight),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpace.s12,
            vertical: AppSpace.s8,
          ),
          decoration: AppDecoration(
            color: palette.surfaceFill,
            gradient: selected ? palette.softFill : null,
            border: selected
                ? palette.accentUi
                : hovered
                ? palette.edge
                : palette.line,
            highlight: selected ? null : palette.highlight,
            radius: AppRadius.md,
          ),
          child: Row(
            spacing: AppSpace.s12,
            children: [
              Icon(
                spec.icon,
                size: AppIconSize.normal,
                color: selected ? palette.onAccentSoft : palette.muted,
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: AppSpace.s4,
                  children: [
                    Text(
                      spec.title,
                      style: AppType.strong.copyWith(color: palette.ink),
                    ),
                    if (widget.showSummary)
                      Text(
                        spec.summary,
                        style: AppType.caption.copyWith(color: mutedColor),
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 4-column step progress radio group (`.ai-flow`).
///
/// Stacks invisible bold sizers for every feature so switching features or
/// steps never changes the height of the page at any width or text scale.
class _StepFlowBar extends StatelessWidget {
  const _StepFlowBar({
    required this.features,
    required this.activeFeatureIndex,
    required this.activeStep,
    required this.playing,
    required this.fillAnimation,
    required this.onSelectStep,
  });

  final List<ShowcaseFeatureSpec> features;
  final int activeFeatureIndex;
  final int activeStep;
  final bool playing;
  final Animation<double> fillAnimation;
  final ValueChanged<int> onSelectStep;

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    final activeFeature = features[activeFeatureIndex];

    Widget sizer(ShowcaseFeatureSpec feature) => ExcludeSemantics(
      child: IgnorePointer(
        child: Visibility.maintain(
          visible: false,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpace.s8,
            children: [
              for (final stepLabel in feature.stepLabels)
                Expanded(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: density.control),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpace.s4,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: AppSpace.s8,
                        children: [
                          const SizedBox(height: 4),
                          Text(stepLabel, style: AppType.label),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );

    return Stack(
      alignment: AlignmentDirectional.topStart,
      children: [
        for (final feature in features) sizer(feature),
        Semantics(
          container: true,
          explicitChildNodes: true,
          label: '演示步骤',
          child: RadioGroup<int>(
            groupValue: activeStep,
            onChanged: (next) {
              if (next != null) onSelectStep(next);
            },
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: AppSpace.s8,
              children: [
                for (var i = 0; i < activeFeature.stepLabels.length; i++)
                  Expanded(
                    child: _StepRadioButton(
                      key: ValueKey('demo-step-${activeFeature.id}-$i'),
                      value: i,
                      label: activeFeature.stepLabels[i],
                      active: i == activeStep,
                      past: i < activeStep,
                      playing: playing,
                      fillAnimation: fillAnimation,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _StepRadioButton extends StatefulWidget {
  const _StepRadioButton({
    super.key,
    required this.value,
    required this.label,
    required this.active,
    required this.past,
    required this.playing,
    required this.fillAnimation,
  });

  final int value;
  final String label;
  final bool active;
  final bool past;
  final bool playing;
  final Animation<double> fillAnimation;

  @override
  State<_StepRadioButton> createState() => _StepRadioButtonState();
}

class _StepRadioButtonState extends State<_StepRadioButton>
    with RadioClient<int> {
  @override
  final focusNode = FocusNode(debugLabel: 'ShowcaseStep');
  @override
  bool get tristate => false;
  @override
  int get radioValue => widget.value;
  @override
  bool get enabled => true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    registry = RadioGroup.maybeOf<int>(context);
  }

  @override
  void dispose() {
    registry = null;
    focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final active = widget.active;

    return Pressable(
      label: '${widget.value + 1}. ${widget.label}',
      button: false,
      bounce: false,
      checked: active,
      exclusive: true,
      radius: AppRadius.xs,
      focusNode: focusNode,
      onPress: () => registry?.onChanged(widget.value),
      builder: (context, state) {
        final hovered = state == PressState.hovered;
        final textColor = active || hovered ? palette.ink : palette.muted;
        return ConstrainedBox(
          constraints: BoxConstraints(minHeight: density.control),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: AppSpace.s8,
              children: [
                SizedBox(
                  height: 4,
                  child: active && widget.playing
                      ? AnimatedBuilder(
                          animation: widget.fillAnimation,
                          builder: (_, _) => _StepTrackBar(
                            palette: palette,
                            progress: widget.fillAnimation.value,
                          ),
                        )
                      : _StepTrackBar(
                          palette: palette,
                          progress: widget.past || active ? 1.0 : 0.0,
                        ),
                ),
                Text(
                  widget.label,
                  style: (active ? AppType.label : AppType.caption).copyWith(
                    color: textColor,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _StepTrackBar extends StatelessWidget {
  const _StepTrackBar({required this.palette, required this.progress});

  final AppPalette palette;
  final double progress;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _StepTrackPainter(palette, progress.clamp(0.0, 1.0)),
    size: Size.infinite,
  );
}

class _StepTrackPainter extends CustomPainter {
  const _StepTrackPainter(this.palette, this.progress);

  final AppPalette palette;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final track = Offset.zero & size;
    canvas.clipRRect(
      RRect.fromRectAndRadius(track, Radius.circular(size.height / 2)),
    );
    paintBar(
      canvas,
      track,
      Rect.fromLTWH(0, 0, size.width * math.max(0.0, progress), size.height),
      palette.track,
    );
  }

  @override
  bool shouldRepaint(_StepTrackPainter old) =>
      palette != old.palette || progress != old.progress;
}

/// Stacks all feature descriptions in the same slot (`.ai-text`) so the height
/// is always the tallest feature's text and never jumps when switching items.
class _DescriptionStack extends StatelessWidget {
  const _DescriptionStack({
    required this.features,
    required this.activeIndex,
    required this.showSummary,
  });

  final List<ShowcaseFeatureSpec> features;
  final int activeIndex;
  final bool showSummary;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    Widget block(ShowcaseFeatureSpec feature) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s4,
      children: [
        if (showSummary)
          Text(
            feature.summary,
            style: AppType.body.copyWith(color: palette.ink),
          ),
        Text(feature.usage, style: AppType.body.copyWith(color: palette.muted)),
      ],
    );

    return Stack(
      alignment: AlignmentDirectional.topStart,
      children: [
        for (var i = 0; i < features.length; i++)
          if (i == activeIndex)
            block(features[i])
          else
            ExcludeSemantics(
              child: Visibility.maintain(
                visible: false,
                child: block(features[i]),
              ),
            ),
      ],
    );
  }
}
