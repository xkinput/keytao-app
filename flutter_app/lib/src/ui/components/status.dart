import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../app_icons.dart';
import '../theme/breakpoints.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'fields.dart' show paintBar;
import 'page.dart' show PageVisibilityScope;
import 'surface.dart';

enum Tone { neutral, accent, success, warning, error }

mixin _PageSettledLoopMixin<T extends StatefulWidget> on State<T> {
  ValueListenable<bool>? _settled;
  bool _reducedMotion = false;

  AnimationController get loopController;
  bool get loopReverse => false;

  bool get _shouldAnimate => !_reducedMotion && (_settled?.value ?? true);

  void _syncLoop() {
    if (_shouldAnimate) {
      if (!loopController.isAnimating) {
        loopController.repeat(reverse: loopReverse);
      }
    } else if (_reducedMotion) {
      loopController.value = 0;
    } else if (loopController.isAnimating) {
      loopController.stop(canceled: false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reducedMotion = AppMotion.reduced(context);
    final settled = PageVisibilityScope.settledOf(context);
    if (!identical(settled, _settled)) {
      _settled?.removeListener(_syncLoop);
      _settled = settled;
      _settled?.addListener(_syncLoop);
    }
    _syncLoop();
  }

  @override
  void dispose() {
    _settled?.removeListener(_syncLoop);
    super.dispose();
  }
}

/// Repeats while it is on screen. Under reduced motion it stays at the start.
class _Loop extends StatefulWidget {
  const _Loop({required this.period, required this.builder});
  final Duration period;
  final ValueWidgetBuilder<double> builder;

  @override
  State<_Loop> createState() => _LoopState();
}

class _LoopState extends State<_Loop>
    with SingleTickerProviderStateMixin, _PageSettledLoopMixin<_Loop> {
  late final _controller = AnimationController(
    vsync: this,
    duration: widget.period,
  );

  @override
  AnimationController get loopController => _controller;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: _controller,
    builder: widget.builder,
  );
}

/// A turning circle inside a control.
class Spinner extends StatefulWidget {
  const Spinner({super.key, required this.size, this.color});
  final double size;
  final Color? color;

  @override
  State<Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<Spinner>
    with SingleTickerProviderStateMixin, _PageSettledLoopMixin<Spinner> {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 1),
  );

  @override
  AnimationController get loopController => _controller;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: RotationTransition(
      turns: _controller,
      child: Icon(AppIcons.loader2, size: widget.size, color: widget.color),
    ),
  );
}

/// Fades its child to half and back, for content that is still loading.
class LoadingPulse extends StatefulWidget {
  const LoadingPulse({super.key, required this.child});
  final Widget child;

  @override
  State<LoadingPulse> createState() => _LoadingPulseState();
}

class _LoadingPulseState extends State<LoadingPulse>
    with SingleTickerProviderStateMixin, _PageSettledLoopMixin<LoadingPulse> {
  late final _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  );
  late final _opacity = Tween<double>(begin: 1.0, end: 0.5).animate(
    CurvedAnimation(parent: _controller, curve: Curves.easeInOut),
  );

  @override
  AnimationController get loopController => _controller;

  @override
  bool get loopReverse => true;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: FadeTransition(opacity: _opacity, child: widget.child),
  );
}

/// A short state next to a title.
class StatusBadge extends StatelessWidget {
  const StatusBadge(
    this.label, {
    super.key,
    this.tone = Tone.neutral,
    this.icon,
  });
  final String label;
  final Tone tone;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final (fill, ink) = switch (tone) {
      Tone.neutral => (
        palette.tinted ? palette.tint : palette.control,
        palette.mutedControl,
      ),
      Tone.accent => (
        palette.tinted ? palette.tint : null,
        palette.onAccentSoft,
      ),
      Tone.success => (palette.successBackground, palette.successForeground),
      Tone.warning => (palette.warningSoft, palette.warningText),
      Tone.error => (palette.errorSoft, palette.error),
    };
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpace.s4,
        vertical: AppSpace.s2,
      ),
      decoration: AppDecoration(
        color: fill,
        gradient: fill == null ? palette.softFill : null,
        radius: AppRadius.xs,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s4,
        children: [
          if (icon case final icon?) Icon(icon, size: 12, color: ink),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.label.copyWith(color: ink),
            ),
          ),
        ],
      ),
    );
  }
}

/// A coloured dot with its state in words.
class StatusDot extends StatelessWidget {
  const StatusDot(this.label, {super.key, this.tone = Tone.neutral});
  final String label;
  final Tone tone;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      spacing: AppSpace.s8,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: AppDecoration(
            color: switch (tone) {
              Tone.neutral => palette.controlBorder,
              Tone.accent => palette.accentUi,
              Tone.success => palette.success,
              Tone.warning => palette.warning,
              Tone.error => palette.error,
            },
            radius: AppRadius.full,
          ),
        ),
        Flexible(child: Text(label, style: AppType.body)),
      ],
    );
  }
}

/// News or trouble for a whole page or section: one action and a way to
/// close it. [tone] is accent for news, warning or error for trouble.
class NoticeBanner extends StatelessWidget {
  const NoticeBanner({
    super.key,
    this.tone = Tone.accent,
    this.icon,
    required this.title,
    this.description,
    this.child,
    this.actions = const [],
    this.onDismiss,
    this.dismissLabel = '关闭提示',
    this.dismissKey,
  });

  final Tone tone;
  final IconData? icon;
  final String title;
  final String? description;

  /// Below the text, such as an [AppProgress].
  final Widget? child;
  final List<Widget> actions;
  final VoidCallback? onDismiss;
  final String dismissLabel;
  final Key? dismissKey;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final (fill, ink, symbol) = switch (tone) {
      Tone.error => (palette.errorSoft, palette.error, AppIcons.alertCircle),
      Tone.warning => (
        palette.warningSoft,
        palette.warning,
        AppIcons.alertTriangle,
      ),
      _ => (palette.infoFill, palette.accentUi, AppIcons.infoCircle),
    };
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: AppType.strong),
        if (description case final text?) Text(text, style: AppType.body),
        ?child,
      ],
    );
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.only(
          left: AppSpace.s16,
          right: onDismiss == null ? AppSpace.s16 : AppSpace.s8,
        ),
        decoration: AppDecoration(
          color: fill,
          border: palette.line,
          highlight: palette.highlight,
          radius: AppRadius.lg,
        ),
        child: PaletteScope(
          palette: palette.onTint,
          child: Row(
            crossAxisAlignment: WidthClass.of(context) == WidthClass.compact
                ? CrossAxisAlignment.start
                : CrossAxisAlignment.center,
            spacing: AppSpace.s12,
            children: [
              Expanded(
                child: ConstrainedBox(
                  // `.k-banner` keeps its icon and title at top 12 even when
                  // the centred desktop close button makes a one-line banner
                  // 48 px tall (`base.css:302, 306, 419`).
                  constraints: BoxConstraints(
                    minHeight:
                        onDismiss != null && !AppDensity.of(context).isTouch
                        ? 48
                        : 0,
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.topStart,
                    heightFactor: 1,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpace.s12,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: AppSpace.s12,
                        children: [
                          Icon(
                            icon ?? symbol,
                            size: AppIconSize.normal,
                            color: ink,
                          ),
                          Expanded(child: _content(text)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (onDismiss case final onDismiss?)
                Padding(
                  // Its icon lines up with the title.
                  padding: EdgeInsets.symmetric(
                    vertical: AppDensity.of(context).isTouch ? 0 : AppSpace.s8,
                  ),
                  child: AppIconButton(
                    AppIcons.x,
                    key: dismissKey,
                    label: dismissLabel,
                    color: palette.ink,
                    onPress: onDismiss,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _content(Widget text) => LayoutBuilder(
    builder: (context, constraints) {
      if (actions.isEmpty) return text;
      final bar = ActionBar(children: actions);
      final touch = AppDensity.of(context).isTouch;
      // As wide as a Chinese character.
      final em = MediaQuery.textScalerOf(context).scale(14);
      var room = 200.0 + AppSpace.s8;
      for (final action in actions) {
        room += action is AppButton
            ? AppSpace.s8 +
                  em * action.label.length +
                  (touch ? 32 : 24) +
                  (action.icon == null
                      ? 0
                      : touch
                      ? 28
                      : 24)
            : 76;
      }
      // The text keeps 200.
      return constraints.maxWidth >= room
          ? Row(
              spacing: AppSpace.s16,
              children: [
                Expanded(child: text),
                bar,
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: AppSpace.s8,
              children: [text, bar],
            );
    },
  );
}

/// What a list shows when it has nothing.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    this.icon = AppIcons.search,
    required this.title,
    this.description,
    this.actions = const [],
  });
  final IconData icon;
  final String title;
  final String? description;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Center(
      heightFactor: 1,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: AppSpace.s32,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s8,
          children: [
            Icon(icon, size: AppIconSize.large, color: palette.mutedControl),
            Text(title, textAlign: TextAlign.center, style: AppType.strong),
            if (description case final text?)
              Text(
                text,
                textAlign: TextAlign.center,
                style: AppType.body.copyWith(color: palette.muted),
              ),
            if (actions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: AppSpace.s8),
                child: ActionBar(
                  alignment: WrapAlignment.center,
                  children: actions,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Lines in place of text that is still loading.
class Skeleton extends StatelessWidget {
  const Skeleton({super.key, this.lines = 3, this.label = '加载中'});
  final int lines;
  final String label;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Semantics(
      container: true,
      label: label,
      child: LoadingPulse(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: AppSpace.s8,
          children: [
            for (var line = 0; line < lines; line++)
              FractionallySizedBox(
                widthFactor: line > 0 && line == lines - 1 ? .6 : 1,
                child: Container(
                  height: 12,
                  decoration: AppDecoration(
                    color: palette.control,
                    radius: AppRadius.xs,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Work with a name. [value] is 0 to 1, or null while the end is unknown.
class AppProgress extends StatelessWidget {
  const AppProgress({
    super.key,
    required this.label,
    this.value,
    this.gap = AppSpace.s8,
  });
  final String label;
  final double? value;

  /// Space between the label row and the bar (4 in compact rows).
  final double gap;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final value = this.value?.clamp(0.0, 1.0);
    final percent = value == null ? null : '${(value * 100).round()}%';
    final style = AppType.caption
        .merge(AppType.tabular)
        .copyWith(color: palette.mutedControl);
    return Semantics(
      container: true,
      label: label,
      value: percent,
      child: ExcludeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: gap,
          children: [
            Row(
              spacing: AppSpace.s12,
              children: [
                Expanded(child: Text(label, style: style)),
                if (percent != null) Text(percent, style: style),
              ],
            ),
            SizedBox(
              height: 4,
              child: value == null && AppMotion.reduced(context)
                  ? _bar(palette, 0, .4)
                  : value == null
                  ? _Loop(
                      period: const Duration(milliseconds: 1400),
                      builder: (_, turn, _) => _bar(
                        palette,
                        AppMotion.ease.transform(turn) * 1.4 - .4,
                        .4,
                      ),
                    )
                  : TweenAnimationBuilder<double>(
                      tween: Tween(end: value),
                      duration: AppMotion.of(context, AppMotion.mid),
                      curve: AppMotion.ease,
                      builder: (_, value, _) => _bar(palette, 0, value),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bar(AppPalette palette, double start, double length) => CustomPaint(
    painter: _BarPainter(palette, start, length),
    size: Size.infinite,
  );
}

class _BarPainter extends CustomPainter {
  _BarPainter(this.palette, this.start, this.length);
  final AppPalette palette;
  final double start, length;

  @override
  void paint(Canvas canvas, Size size) {
    final track = Offset.zero & size;
    canvas.clipRRect(
      RRect.fromRectAndRadius(track, Radius.circular(size.height / 2)),
    );
    paintBar(
      canvas,
      track,
      Rect.fromLTWH(size.width * start, 0, size.width * length, size.height),
      palette.track,
    );
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      palette != old.palette || start != old.start || length != old.length;
}
