import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show LoadingPulse;
import '../search/search_reveal.dart' show SearchMark;
import 'theme_thumbnail.dart';

/// Cards in a grid of equal columns.
class ThemeGrid extends StatefulWidget {
  const ThemeGrid({
    super.key,
    required this.count,
    required this.card,
    this.current = -1,
    this.revealIndex = -1,
    this.whole = false,
  });
  final int count;
  final IndexedWidgetBuilder card;

  /// The current theme, which has to be in sight.
  final int current;

  /// A theme requested by App search, which also has to be in sight.
  final int revealIndex;

  /// Shows every card at once.
  final bool whole;

  @override
  State<ThemeGrid> createState() => _ThemeGridState();
}

class _ThemeGridState extends State<ThemeGrid> {
  /// Stays on: applying a theme must not close the grid again.
  late bool _all = widget.whole;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      const gap = AppSpace.s12;
      final columns = ((box.maxWidth + gap) / (120 + gap)).floor().clamp(2, 4);
      final first = columns * (columns == 4 ? 2 : 3);
      if (widget.current >= first || widget.revealIndex >= first) _all = true;
      final shown = _all ? widget.count : math.min(first, widget.count);
      final width = (box.maxWidth - gap * (columns - 1)) / columns;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: gap,
        children: [
          Wrap(
            spacing: gap,
            runSpacing: gap,
            children: [
              for (var index = 0; index < shown; index++)
                SizedBox(
                  // A hair less: rounding must not start a new line.
                  width: width - .01,
                  child: widget.card(context, index),
                ),
            ],
          ),
          if (shown < widget.count)
            AppButton(
              '显示全部 ${widget.count} 套',
              icon: AppIcons.chevronDown,
              rank: ButtonRank.ghost,
              onPress: () => setState(() => _all = true),
            ),
        ],
      );
    },
  );
}

/// Cards in two lines that scroll sideways, for a phone.
class ThemeStrip extends StatefulWidget {
  const ThemeStrip({
    super.key,
    required this.count,
    required this.card,
    this.current = -1,
    this.revealIndex = -1,
    this.height,
  });
  final int count;
  final IndexedWidgetBuilder card;
  final int current;
  final int revealIndex;
  final double? height;

  static const _width = 152.0;

  @override
  State<ThemeStrip> createState() => _ThemeStripState();
}

class _ThemeStripState extends State<ThemeStrip> {
  int get _rows => widget.count > 2 ? 2 : 1;

  double _offsetFor(int index) =>
      math.max(0, index ~/ _rows) * (ThemeStrip._width + AppSpace.s12);

  /// Opens at the revealed or current theme.
  late final _scroll = ScrollController(
    initialScrollOffset: _offsetFor(
      widget.revealIndex >= 0 ? widget.revealIndex : widget.current,
    ),
  );

  @override
  void didUpdateWidget(ThemeStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.revealIndex >= 0 &&
        widget.revealIndex != oldWidget.revealIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        final target = _offsetFor(
          widget.revealIndex,
        ).clamp(0.0, _scroll.position.maxScrollExtent);
        _scroll.jumpTo(target);
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cardHeight =
        widget.height ?? ThemeCard.heightOf(context, ThemeStrip._width);
    return SizedBox(
      height: _rows * cardHeight + (_rows - 1) * AppSpace.s12,
      child: GridView.builder(
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.zero,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: _rows,
          mainAxisExtent: ThemeStrip._width,
          crossAxisSpacing: AppSpace.s12,
          mainAxisSpacing: AppSpace.s12,
        ),
        itemCount: widget.count,
        itemBuilder: widget.card,
      ),
    );
  }
}

/// One theme: its picture, its name and a menu. The size does not depend on
/// the theme or on whether it is the current one.
class ThemeCard extends StatelessWidget {
  const ThemeCard({
    super.key,
    required this.controller,
    required this.theme,
    required this.working,
    required this.menu,
    required this.onApply,
    this.base = false,
  });
  final AppController controller;
  final ThemeSummaryDto theme;

  /// This theme is being applied.
  final bool working;

  /// The built-in theme that the current custom theme was forked from.
  final bool base;
  final List<List<MenuEntry>> menu;

  /// Null for the current theme and while nothing can be saved.
  final VoidCallback? onApply;

  /// Two lines of text.
  static double _nameHeight(BuildContext context) {
    final density = AppDensity.of(context);
    const style = AppType.body;
    final line = MediaQuery.textScalerOf(context).scale(style.fontSize!);
    return math.max(
      density.isTouch ? 56 : 48,
      line * style.height! * 2 + AppSpace.s4,
    );
  }

  static double heightOf(BuildContext context, double width) {
    const borders = 2 * AppDecoration.borderWidth;
    return (width - borders) / ThemeThumbnail.ratio +
        _nameHeight(context) +
        borders;
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context), density = AppDensity.of(context);
    final touch = density.isTouch, current = theme.current;
    final outlined = current || base;
    const corner = Radius.circular(AppRadius.md);
    return SearchMark(
      targetId: 'theme:${theme.id}',
      radius: AppRadius.md,
      inset: EdgeInsets.zero,
      child: Stack(
        children: [
        Pressable(
          label: '应用主题 ${theme.name}',
          radius: AppRadius.md,
          checked: current,
          exclusive: true,
          onPress: onApply,
          builder: (context, state) => Container(
            decoration: AppDecoration(
              color: palette.surfaceFill,
              gradient: current ? palette.softFill : null,
              border: palette.line,
              highlight: palette.highlight,
              radius: AppRadius.md,
            ),
            foregroundDecoration:
                !outlined &&
                    (state == PressState.hovered || state == PressState.pressed)
                ? BoxDecoration(
                    borderRadius: const BorderRadius.all(corner),
                    border: Border.all(color: palette.controlBorder),
                  )
                : null,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ClipRRect(
                  borderRadius: const BorderRadius.vertical(top: corner),
                  child: ThemeThumbnail(controller: controller, theme: theme),
                ),
                Container(
                  height: _nameHeight(context),
                  alignment: AlignmentDirectional.centerStart,
                  padding: EdgeInsets.symmetric(
                    horizontal: touch ? AppSpace.s12 : AppSpace.s8,
                  ),
                  child: Text(
                    theme.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.body.copyWith(
                      color: current ? palette.onAccentSoft : palette.ink,
                      fontWeight: current ? FontWeight.w600 : null,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (current || base || working)
          Positioned(
            right: AppSpace.s8,
            bottom: _nameHeight(context) + AppSpace.s8 + AppDecoration.borderWidth,
            child: IgnorePointer(
              child: Container(
                width: 20,
                height: 20,
                alignment: Alignment.center,
                decoration: AppDecoration(
                  color: base && !current ? palette.opaque.surfaceFill : null,
                  gradient: base && !current ? null : AppPalette.accentFill,
                  shadows: palette.shadowThumb,
                  radius: AppRadius.full,
                ),
                child: working
                    ? Spinner(size: 14, color: AppPalette.onAccent)
                    : Icon(
                        base && !current ? AppIcons.pencil : AppIcons.check,
                        size: AppIconSize.small,
                        color: base && !current
                            ? palette.accentUi
                            : AppPalette.onAccent,
                      ),
              ),
            ),
          ),
        Positioned(
          right: touch ? 1 : 5,
          top: touch ? 1 : 5,
          child: Stack(
            alignment: Alignment.center,
            children: [
              // The picture below can have any colour.
              Container(
                width: touch ? 28 : 20,
                height: touch ? 28 : 20,
                decoration: AppDecoration(
                  color: palette.opaque.surfaceFill,
                  radius: AppRadius.full,
                ),
              ),
              AppMenuButton(
                label: '${theme.name} 主题操作',
                groups: menu,
                small: true,
              ),
            ],
          ),
        ),
        if (outlined)
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: const BorderRadius.all(corner),
                  border: Border.all(color: palette.accentUi, width: 2),
                ),
              ),
            ),
          ),
      ],
      ),
    );
  }
}

/// The place of a [ThemeCard] while the library loads.
class ThemeCardSkeleton extends StatelessWidget {
  const ThemeCardSkeleton({super.key});

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: LoadingPulse(
      child: Container(
        height: 112,
        decoration: AppDecoration(
          color: AppPalette.of(context).control,
          radius: AppRadius.md,
        ),
      ),
    ),
  );
}
