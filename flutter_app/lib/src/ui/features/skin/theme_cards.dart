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
      final columns = ((box.maxWidth + gap) / (150 + gap)).floor().clamp(2, 4);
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

/// Cards in one line that scrolls sideways, for a phone.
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

  static const _width = 158.0;

  @override
  State<ThemeStrip> createState() => _ThemeStripState();
}

class _ThemeStripState extends State<ThemeStrip> {
  double _offsetFor(int index) =>
      math.max(0, index) * (ThemeStrip._width + AppSpace.s12);

  /// Opens at the revealed or current theme.
  late final _scroll = ScrollController(
    keepScrollOffset: false,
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
  Widget build(BuildContext context) => SizedBox(
    height: ThemeCard.heightOf(context, ThemeStrip._width),
    child: GridView.builder(
      controller: _scroll,
      scrollDirection: Axis.horizontal,
      padding: EdgeInsets.zero,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 1,
        mainAxisExtent: ThemeStrip._width,
        mainAxisSpacing: AppSpace.s12,
      ),
      itemCount: widget.count,
      itemBuilder: widget.card,
    ),
  );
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

  /// One line of text, and room for the menu button.
  static double _nameHeight(BuildContext context) {
    final density = AppDensity.of(context);
    const style = AppType.body;
    final line = MediaQuery.textScalerOf(context).scale(style.fontSize!);
    return math.max(
      density.isTouch ? 44 : 36,
      line * style.height! + AppSpace.s8,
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
    const innerCorner = Radius.circular(
      AppRadius.md - AppDecoration.borderWidth,
    );
    final menuEnd = touch ? AppSpace.s4 : AppSpace.s8;
    final menuWidth = touch ? density.control : 24.0;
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
                  borderRadius: const BorderRadius.vertical(top: innerCorner),
                  child: ThemeThumbnail(controller: controller, theme: theme),
                ),
                Container(
                  height: _nameHeight(context),
                  alignment: AlignmentDirectional.centerStart,
                  padding: EdgeInsetsDirectional.fromSTEB(
                    AppSpace.s12,
                    0,
                    menuEnd + menuWidth + AppSpace.s4,
                    0,
                  ),
                  child: Text(
                    theme.name,
                    maxLines: 1,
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
            left: AppSpace.s8 + AppDecoration.borderWidth,
            top: AppSpace.s8 + AppDecoration.borderWidth,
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
        PositionedDirectional(
          end: menuEnd + AppDecoration.borderWidth,
          bottom: AppDecoration.borderWidth,
          height: _nameHeight(context),
          child: Center(
            child: AppMenuButton(
              label: '${theme.name} 主题操作',
              groups: menu,
              small: true,
            ),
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
        decoration: AppDecoration(
          color: AppPalette.of(context).control,
          radius: AppRadius.md,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.symmetric(
                horizontal: AppDecoration.borderWidth,
              ),
              child: AspectRatio(aspectRatio: ThemeThumbnail.ratio),
            ),
            SizedBox(
              height:
                  ThemeCard._nameHeight(context) +
                  2 * AppDecoration.borderWidth,
            ),
          ],
        ),
      ),
    ),
  );
}
