import 'dart:math' as math;

import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../schema_logo.dart' show SchemaLogo;
import '../search/search_reveal.dart' show SearchMark;
import 'scheme_view.dart';

/// A package of the library: a full card with a pointer, a compact card on
/// touch whose sheet holds the remaining actions and details.
class SchemeCard extends StatelessWidget {
  const SchemeCard({
    super.key,
    required this.controller,
    required this.view,
    this.singleColumn = false,
  });
  final AppController controller;

  /// Reads the state again while the menu lies open as a sheet.
  final SchemeView Function(BuildContext context) view;

  /// True when the touch library fits only one column, so compact cards only
  /// reserve one line of name instead of aligning rows to two lines.
  final bool singleColumn;

  @override
  Widget build(BuildContext context) {
    final initial = view(context);
    final tracksProgress =
        initial.job != null ||
        initial.actions.any((a) => a.busy) ||
        controller.installingSchemeKey == initial.schemeKey ||
        controller.deployingSchemeKey == initial.schemeKey ||
        controller.hasPackageDeployProgress;
    if (tracksProgress) {
      return VisibleListenableBuilder(
        listenable: controller.progressListenable,
        builder: (context, _) => _buildCard(context, view(context)),
      );
    }
    return _buildCard(context, initial);
  }

  Widget _buildCard(BuildContext context, SchemeView view) {
    final touch = AppDensity.of(context).isTouch;
    return SearchMark(
      targetId: 'scheme:${view.schemeKey}',
      radius: AppRadius.lg,
      inset: EdgeInsets.zero,
      child: _PackageMenu(
        key: ValueKey('scheme-package-${view.schemeKey}'),
        controller: controller,
        view: view,
        touch: touch,
        read: () => this.view(context),
        builder: (context, {required more, required openSheet}) => touch
            ? _SchemeCompactCard(
                controller: controller,
                view: view,
                singleColumn: singleColumn,
                onOpenSheet: openSheet,
              )
            : _SchemeBox(controller: controller, view: view, more: more),
      ),
    );
  }
}

/// Whether 当前方案 is about this one, ready to type or not.
bool _isCurrent(AppController c, SchemeView view) =>
    c.activeSchemeDownloaded && c.activeSchemeKey == view.schemeKey;

class _SchemeBox extends StatelessWidget {
  const _SchemeBox({required this.controller, required this.view, this.more});
  final AppController controller;
  final SchemeView view;
  final Widget? more;

  @override
  Widget build(BuildContext context) => AppCard(
    look: _isCurrent(controller, view) ? CardLook.selected : CardLook.plain,
    children: [
      Row(
        children: [
          SchemeLogoTile(
            controller: controller,
            schemeKey: view.schemeKey,
            name: view.name,
          ),
          const SizedBox(width: AppSpace.s12),
          Expanded(
            child: _Title(
              view: view,
              below: [
                if (view.caption(full: true) != null) _AdaptiveCaption(view),
              ],
            ),
          ),
          // The dots end where the text of the card does.
          if (more case final more?)
            Transform.translate(
              offset: const Offset(AppSpace.s8, 0),
              child: more,
            ),
        ],
      ),
      for (final error in view.errors)
        Semantics(
          liveRegion: true,
          child: SelectionArea(
            child: Text(
              error,
              style: AppType.caption.copyWith(
                color: AppPalette.of(context).error,
              ),
            ),
          ),
        ),
      ConstrainedBox(
        constraints: BoxConstraints(minHeight: AppDensity.of(context).control),
        child: view.job == null
            ? Wrap(
                alignment: WrapAlignment.spaceBetween,
                runAlignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: AppSpace.s8,
                runSpacing: AppSpace.s8,
                children: [
                  if (view.actions.isNotEmpty)
                    ActionBar(children: _buttons(view)),
                  if (view.badges.isNotEmpty) _Badges(view.badges),
                ],
              )
            : Row(
                spacing: AppSpace.s8,
                children: [
                  Expanded(child: _job(view.job!)),
                  ..._buttons(view),
                ],
              ),
      ),
    ],
  );
}

/// Room in a line for a tile, a name of six characters and its [buttons].
bool lineHasRoom(BuildContext context, BoxConstraints box, {int buttons = 1}) =>
    box.maxWidth >=
    52 + 48 * buttons + MediaQuery.textScalerOf(context).scale(160);

/// True when [view] has a failed job error (ignoring [AppController.releaseError]
/// alone, which is not a failed job and only stands in the sheet).
bool _hasJobFailure(AppController c, SchemeView view) {
  if (view.badges.any((badge) => badge.tone == Tone.error)) return true;
  final release = c.scheme == view.schemeKey ? c.releaseError : null;
  if (release == null) return view.errors.isNotEmpty;
  var skipped = false;
  for (final error in view.errors) {
    if (!skipped && error == release) {
      skipped = true;
      continue;
    }
    return true;
  }
  return false;
}

bool _hasSheet(SchemeView view) =>
    view.job != null ||
    view.badges.isNotEmpty ||
    view.errors.isNotEmpty ||
    view.actions.isNotEmpty ||
    view.variants != null ||
    view.menu.any((group) => group.isNotEmpty) ||
    view.caption(full: true) != view.compactCaption;

typedef _CompactSubline = ({
  SchemeJob? job,
  String? text,
  Color? color,
  bool bold,
  String semantics,
});

_CompactSubline? _sublineOf(
  AppPalette palette,
  AppController c,
  SchemeView view,
) {
  if (view.job case final job?) {
    final percent = job.value == null
        ? null
        : '${(job.value!.clamp(0.0, 1.0) * 100).round()}%';
    return (
      job: job,
      text: null,
      color: null,
      bold: false,
      semantics: percent == null ? job.label : '${job.label} $percent',
    );
  }
  if (_hasJobFailure(c, view)) {
    final errorBadge = view.badges
        .where((badge) => badge.tone == Tone.error)
        .firstOrNull;
    final label = errorBadge?.label ?? '失败';
    return (
      job: null,
      text: label,
      color: palette.error,
      bold: true,
      semantics: label,
    );
  }
  if (view.inUse) {
    return (
      job: null,
      text: inUseBadge.label,
      color: palette.onAccentSoft,
      bold: true,
      semantics: inUseBadge.label,
    );
  }
  final warning = view.badges
      .where((badge) => badge.tone == Tone.warning)
      .firstOrNull;
  if (warning != null) {
    return (
      job: null,
      text: warning.label,
      color: palette.warningText,
      bold: true,
      semantics: warning.label,
    );
  }
  if (view.badges.firstOrNull case final badge?) {
    final color = switch (badge.tone) {
      Tone.accent => palette.onAccentSoft,
      Tone.success => palette.success,
      Tone.warning => palette.warningText,
      Tone.error => palette.error,
      Tone.neutral => palette.muted,
    };
    return (
      job: null,
      text: badge.label,
      color: color,
      bold: true,
      semantics: badge.label,
    );
  }
  if (view.compactCaption case final caption?) {
    return (
      job: null,
      text: caption,
      color: palette.muted,
      bold: false,
      semantics: caption,
    );
  }
  return null;
}

const _compactNameStyle = TextStyle(
  fontSize: 15,
  height: 19 / 15,
  fontWeight: FontWeight.w600,
  letterSpacing: 0,
  leadingDistribution: TextLeadingDistribution.even,
);

class _SchemeCompactCard extends StatelessWidget {
  const _SchemeCompactCard({
    required this.controller,
    required this.view,
    this.singleColumn = false,
    this.onOpenSheet,
  });

  final AppController controller;
  final SchemeView view;
  final bool singleColumn;
  final VoidCallback? onOpenSheet;

  @override
  Widget build(BuildContext context) {
    final selected = _isCurrent(controller, view);
    final basePalette = AppPalette.of(context);
    final palette = selected ? basePalette.onTint : basePalette;
    final subline = _sublineOf(palette, controller, view);
    final action = view.actions.lastOrNull;
    final scaler = MediaQuery.textScalerOf(context);
    // Multi-column rows reserve two lines of name so every row aligns; a single
    // column reserves one line of name plus the subline, still >= 44 + padding.
    final nameLines = singleColumn ? 1 : 2;
    final minHeight = math.max(
      singleColumn ? 44.0 + 16 : 0.0,
      16 +
          scaler.scale(15) * (19 / 15) * nameLines +
          scaler.scale(12) * (16 / 12),
    );

    Widget content = LayoutBuilder(
      builder: (context, box) {
        final narrow = box.maxWidth < 170;
        final tileSize = narrow ? 28.0 : 36.0;
        // Container adds 1 px border on each side.
        final left = narrow ? 7.0 : 9.0;
        final tileGap = narrow ? 6.0 : (box.maxWidth >= 190 ? 8.0 : 6.0);
        final buttonEnd = narrow ? 2.0 : 4.0;
        final right = action == null
            ? left
            : (narrow ? 47.0 : 51.0);
        final cardLabel = [view.name, ?subline?.semantics].join('，');

        Widget surface(PressState state) => Container(
          constraints: BoxConstraints(minHeight: minHeight),
          padding: EdgeInsetsDirectional.fromSTEB(left, 7, right, 7),
          decoration: AppDecoration(
            color: switch (state) {
              PressState.pressed when !selected => basePalette.control,
              PressState.hovered when !selected => basePalette.hover,
              _ => basePalette.surfaceFill,
            },
            gradient: selected ? basePalette.softFill : null,
            border: selected ? basePalette.accentUi : basePalette.line,
            highlight: basePalette.highlight,
            radius: AppRadius.lg,
          ),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            heightFactor: 1,
            child: Row(
              children: [
                SchemeLogoTile(
                  controller: controller,
                  schemeKey: view.schemeKey,
                  name: view.name,
                  size: tileSize,
                ),
                SizedBox(width: tileGap),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        view.name,
                        maxLines: subline?.job != null ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: _compactNameStyle.copyWith(color: palette.ink),
                      ),
                      if (subline?.job case final job?)
                        Padding(
                          padding: const EdgeInsets.only(top: AppSpace.s2),
                          child: _CompactProgress(job: job),
                        )
                      else if (subline?.text case final text?)
                        Text(
                          text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              (subline!.bold
                                      ? AppType.label
                                      : AppType.caption.merge(AppType.tabular))
                                  .copyWith(color: subline.color),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );

        final card = onOpenSheet == null
            ? Semantics(container: true, child: surface(PressState.idle))
            : Pressable(
                label: cardLabel,
                radius: AppRadius.lg,
                bounce: false,
                onPress: onOpenSheet,
                builder: (context, state) => surface(state),
              );

        return Stack(
          children: [
            card,
            if (action case final action?)
              PositionedDirectional(
                end: buttonEnd,
                top: 0,
                bottom: 0,
                child: Center(
                  child: _CompactActionButton(
                    action: action,
                    schemeName: view.name,
                  ),
                ),
              ),
          ],
        );
      },
    );

    return selected ? PaletteScope(palette: palette, child: content) : content;
  }
}

/// Looks 40 x 40 with a 44 x 44 touch target, matching picture B.
class _CompactActionButton extends StatelessWidget {
  const _CompactActionButton({required this.action, required this.schemeName});

  final SchemeAction action;
  final String schemeName;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final radius = AppDensity.of(context).controlRadius;
    final label = '${action.label}，$schemeName';
    final enabled = !action.busy && action.onPress != null;
    final button = Semantics(
      container: true,
      child: FTooltip(
        tipBuilder: (context, _) => ExcludeSemantics(child: Text(label)),
        child: Pressable(
          label: label,
          container: false,
          radius: radius,
          onPress: action.busy ? null : action.onPress,
          builder: (context, state) {
            final off = state == PressState.disabled && !action.busy;
            final ink = off ? palette.unselected : palette.ink;
            final decoration = off
                ? AppDecoration(
                    color: palette.tinted ? palette.tint : palette.control,
                    radius: radius,
                  )
                : palette.tinted
                ? AppDecoration(
                    color: palette.tint,
                    gradient: state == PressState.hovered
                        ? (palette.hover, palette.hover)
                        : state == PressState.pressed
                        ? (palette.control, palette.control)
                        : null,
                    highlight: palette.highlight,
                    radius: radius,
                  )
                : AppDecoration(
                    color: state == PressState.pressed
                        ? palette.controlPress
                        : state == PressState.hovered
                        ? palette.controlHover
                        : palette.control,
                    radius: radius,
                  );
            return SizedBox.square(
              dimension: 44,
              child: Center(
                child: AnimatedContainer(
                  duration: AppMotion.of(context, AppMotion.fast),
                  curve: AppMotion.ease,
                  width: 40,
                  height: 40,
                  alignment: Alignment.center,
                  decoration: decoration,
                  child: action.busy
                      ? Spinner(size: AppIconSize.normal, color: ink)
                      : Icon(action.icon, size: AppIconSize.normal, color: ink),
                ),
              ),
            );
          },
        ),
      ),
    );
    if (enabled) return button;
    return GestureDetector(
      excludeFromSemantics: true,
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: button,
    );
  }
}

/// Compact progress row for two-column cards: keeps label and percentage on one
/// line so a downloading card keeps the same height as its row.
class _CompactProgress extends StatelessWidget {
  const _CompactProgress({required this.job});
  final SchemeJob job;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final value = job.value?.clamp(0.0, 1.0);
    final percent = value == null ? null : '${(value * 100).round()}%';
    final style = AppType.caption
        .merge(AppType.tabular)
        .copyWith(color: palette.mutedControl);
    return Semantics(
      container: true,
      label: job.label,
      value: percent,
      child: ExcludeSemantics(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s4,
          children: [
            Row(
              spacing: AppSpace.s2,
              children: [
                Expanded(
                  child: Text(
                    job.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style,
                  ),
                ),
                if (percent != null) Text(percent, style: style),
              ],
            ),
            SizedBox(
              height: 4,
              child: DecoratedBox(
                decoration: AppDecoration(
                  color: palette.track,
                  radius: AppRadius.full,
                ),
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: FractionallySizedBox(
                    widthFactor: value ?? 0.4,
                    child: const DecoratedBox(
                      decoration: AppDecoration(
                        gradient: AppPalette.accentFill,
                        radius: AppRadius.full,
                      ),
                      child: SizedBox.expand(),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Widget _job(SchemeJob job) => AppProgress(label: job.label, value: job.value);

List<Widget> _buttons(SchemeView view) => [
  for (final action in view.actions)
    AppButton(
      action.label,
      icon: action.icon,
      semanticsLabel: '${action.label}，${view.name}',
      busy: action.busy,
      onPress: action.onPress,
    ),
];

const _schemeMarks = {
  'keytao': '键道',
  'xmjd': '星猫',
  'xmjd-feiding': '星猫',
  'txjx': '天行',
  'jaroomaji': 'ロ',
};

/// The logo of a scheme package from disk/CDN, or its text mark when none exists.
class SchemeLogoTile extends StatelessWidget {
  const SchemeLogoTile({
    super.key,
    required this.controller,
    required this.schemeKey,
    required this.name,
    this.size = 40,
  });
  final AppController controller;
  final String schemeKey;
  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (controller.effectiveSchemeLogoPath(schemeKey) == null) {
      return IconTile.text(
        _schemeMarks[schemeKey] ?? name.characters.first,
        size: size,
      );
    }
    return SizedBox.square(
      dimension: size,
      child: Center(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: SchemaLogo(
            controller: controller,
            size: size - 4,
            schemeKey: schemeKey,
            appLogoFallback: false,
          ),
        ),
      ),
    );
  }
}

/// The name with what stands [below] it. With several versions both are the
/// button of their menu.
class _Title extends StatelessWidget {
  const _Title({required this.view, required this.below});
  final SchemeView view;
  final List<Widget> below;

  @override
  Widget build(BuildContext context) {
    final variants = view.variants;
    if (variants == null) return _text();
    return VariantMenu(variants: variants, name: view.name, child: _text());
  }

  Widget _text() => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppSpace.s4,
        children: [
          Flexible(
            child: Text(
              view.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.title,
            ),
          ),
          if (view.variants != null)
            const Icon(AppIcons.chevronDown, size: AppIconSize.small),
        ],
      ),
      ...below,
    ],
  );
}

/// The title of a card whose versions share it. [child] is what to press.
class VariantMenu extends StatelessWidget {
  const VariantMenu({
    super.key,
    required this.variants,
    required this.name,
    required this.child,
  });
  final SchemeVariants variants;
  final String name;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final onSelect = variants.onSelect;
    return AppMenu(
      groups: [
        [
          for (final MapEntry(:key, :value) in variants.options.entries)
            MenuEntry(
              value,
              checked: key == variants.selected,
              onPress: onSelect == null
                  ? null
                  : () {
                      if (key != variants.selected) onSelect(key);
                    },
            ),
        ],
      ],
      trigger:
          (context, {required open, required toggle, required focusNode}) =>
              Pressable(
                key: variants.key,
                label: '切换版本，$name',
                radius: AppRadius.xs,
                bounce: false,
                expanded: open,
                focusNode: focusNode,
                onPress: onSelect == null ? null : toggle,
                builder: (context, _) => ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: AppDensity.of(context).control,
                  ),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    heightFactor: 1,
                    child: child,
                  ),
                ),
              ),
    );
  }
}

class _AdaptiveCaption extends StatelessWidget {
  const _AdaptiveCaption(this.view);
  final SchemeView view;

  @override
  Widget build(BuildContext context) {
    final full = view.caption(full: true);
    if (full == null) return const SizedBox.shrink();
    final short = view.caption(full: false);
    if (short == null || short == full) return _Caption(full);
    return LayoutBuilder(
      builder: (context, constraints) {
        final style = DefaultTextStyle.of(context).style
            .merge(AppType.caption)
            .merge(AppType.tabular);
        final width = TextPainter.computeMaxIntrinsicWidth(
          text: TextSpan(text: full, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        );
        return _Caption(width <= constraints.maxWidth ? full : short);
      },
    );
  }
}

class _Caption extends StatelessWidget {
  const _Caption(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: AppType.caption
        .merge(AppType.tabular)
        .copyWith(color: AppPalette.of(context).muted),
  );
}

class _Badge extends StatelessWidget {
  const _Badge(this.badge);
  final SchemeBadge badge;

  @override
  Widget build(BuildContext context) =>
      StatusBadge(badge.label, tone: badge.tone, icon: badge.icon);
}

class _Badges extends StatelessWidget {
  const _Badges(this.badges);
  final List<SchemeBadge> badges;

  @override
  Widget build(BuildContext context) => Wrap(
    spacing: AppSpace.s8,
    runSpacing: AppSpace.s4,
    children: [for (final badge in badges) _Badge(badge)],
  );
}

/// On pointer: the "…" button and right click menu. On touch: tapping the card
/// opens a sheet with full details, all actions, variants and menu groups.
class _PackageMenu extends StatefulWidget {
  const _PackageMenu({
    super.key,
    required this.controller,
    required this.view,
    required this.touch,
    required this.read,
    required this.builder,
  });
  final AppController controller;
  final SchemeView view;
  final bool touch;
  final SchemeView Function() read;
  final Widget Function(
    BuildContext context, {
    required Widget? more,
    required VoidCallback? openSheet,
  })
  builder;

  @override
  State<_PackageMenu> createState() => _PackageMenuState();
}

class _PackageMenuState extends State<_PackageMenu> {
  /// Of the [AppMenu] below, which has no controller to hand in.
  VoidCallback? _toggle;
  Route<void>? _sheetRoute;
  bool _closingSheet = false;

  String get _label => '更多操作，${widget.view.name}';

  void _closeSheet() {
    final route = _sheetRoute;
    if (route == null || _closingSheet) return;
    _closingSheet = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _closingSheet = false;
      if (_sheetRoute == route) _sheetRoute = null;
      if (!route.isActive) return;
      if (route.isCurrent) {
        route.navigator?.pop();
      } else {
        route.navigator?.removeRoute(route);
      }
    });
  }

  @override
  void dispose() {
    _closeSheet();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.touch) {
      final hasSheet = _hasSheet(widget.view);
      return widget.builder(
        context,
        more: null,
        openSheet: hasSheet ? _openSheet : null,
      );
    }
    final entries = widget.view.menu.expand((group) => group).length;
    if (entries == 0) {
      return widget.builder(context, more: null, openSheet: null);
    }
    return GestureDetector(
      onSecondaryTap: () => _toggle?.call(),
      child: widget.builder(
        context,
        openSheet: null,
        more: AppMenu(
          groups: widget.view.menu,
          trigger:
              (context, {required open, required toggle, required focusNode}) {
                _toggle = toggle;
                return AppIconButton(
                  AppIcons.dots,
                  label: _label,
                  expanded: open,
                  focusNode: focusNode,
                  onPress: toggle,
                );
              },
        ),
      ),
    );
  }

  void _openSheet() {
    showAppDialog<void>(
      context,
      builder: (sheet) {
        _sheetRoute = ModalRoute.of(sheet);
        return ListenableBuilder(
          listenable: Listenable.merge([
            widget.controller,
            widget.controller.progressListenable,
          ]),
          builder: (sheetContext, _) {
            if (!mounted) {
              _closeSheet();
              return const SizedBox.shrink();
            }
            final view = widget.read();
            final palette = AppPalette.of(sheetContext);
            final caption = view.caption(full: true);
            final hasTop =
                caption != null ||
                view.badges.isNotEmpty ||
                view.job != null ||
                view.errors.isNotEmpty;
            return DialogPane(
              title: view.name,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: AppSpace.s16,
                children: [
                  if (hasTop)
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: AppSpace.s8,
                      children: [
                        if (caption case final text?)
                          Text(
                            text,
                            style: AppType.body
                                .merge(AppType.tabular)
                                .copyWith(color: palette.muted),
                          ),
                        if (view.badges.isNotEmpty) _Badges(view.badges),
                        if (view.job case final job?) _job(job),
                        for (final error in view.errors)
                          Semantics(
                            liveRegion: true,
                            child: SelectionArea(
                              child: Text(
                                error,
                                style: AppType.caption.copyWith(
                                  color: palette.error,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  if (view.actions.isNotEmpty)
                    SettingGroup(
                      children: [
                        for (final action in view.actions)
                          _actionLine(sheet, sheetContext, action),
                      ],
                    ),
                  if (view.variants case final variants?)
                    SettingGroup(
                      children: [
                        VariantMenu(
                          variants: variants,
                          name: view.name,
                          child: SettingTile(
                            label: '版本',
                            value: variants.options[variants.selected],
                            enabled: variants.onSelect != null,
                            control: Icon(
                              AppIcons.chevronDown,
                              size: AppIconSize.small,
                              color: variants.onSelect == null
                                  ? palette.unselected
                                  : palette.mutedControl,
                            ),
                          ),
                        ),
                      ],
                    ),
                  for (final group in view.menu)
                    if (group.isNotEmpty)
                      SettingGroup(
                        children: [
                          for (final entry in group)
                            _line(sheet, view.schemeKey, entry),
                        ],
                      ),
                ],
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      _sheetRoute = null;
      _closingSheet = false;
    });
  }

  Widget _actionLine(
    BuildContext sheet,
    BuildContext sheetContext,
    SchemeAction action,
  ) {
    final palette = AppPalette.of(sheetContext);
    if (action.busy) {
      return SettingTile(
        label: action.label,
        leading: Spinner(size: AppIconSize.normal, color: palette.mutedControl),
      );
    }
    final onPress = action.onPress;
    if (onPress == null) {
      return SettingTile(label: action.label, icon: action.icon, enabled: false);
    }
    return SettingTile.action(
      label: action.label,
      icon: action.icon,
      chevron: false,
      onPress: () {
        _sheetRoute = null;
        Navigator.pop(sheet);
        onPress();
      },
    );
  }

  Widget _line(BuildContext sheet, String schemeKey, MenuEntry entry) {
    final onPress = entry.onPress;
    if (onPress == null) {
      final tile = SettingTile(
        label: entry.label,
        icon: entry.icon,
        enabled: false,
      );
      if (entry.label == '隐藏方案' &&
          widget.controller.isSchemeDeployed(schemeKey)) {
        const reason = '已部署的方案不能隐藏';
        return Semantics(
          label: '${entry.label}，$reason',
          excludeSemantics: true,
          child: FTooltip(
            tipBuilder: (_, _) => const ExcludeSemantics(child: Text(reason)),
            child: tile,
          ),
        );
      }
      return tile;
    }
    final line = SettingTile.action(
      label: entry.label,
      icon: entry.icon,
      danger: entry.danger,
      chevron: entry.checked == true,
      endIcon: AppIcons.check,
      onPress: () {
        _sheetRoute = null;
        Navigator.pop(sheet);
        onPress();
      },
    );
    return entry.checked == null
        ? line
        : MergeSemantics(
            child: Semantics(checked: entry.checked, child: line),
          );
  }
}
