import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_icons.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'status.dart' show Spinner;
import 'surface.dart';

const _activate = {
  SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.numpadEnter): ActivateIntent(),
  SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
};

/// The focus ring of every control: 2 wide, 2 away from an edge with
/// [radius]. With [inside] it lies within the edge, for rows in a list.
FFocusedOutlineStyle focusRing(
  BuildContext context,
  double radius, {
  bool inside = false,
}) => FFocusedOutlineStyle(
  color: AppPalette.of(context).focus,
  borderRadius: BorderRadius.circular(inside ? radius : radius + 3),
  width: 2,
  // The stroke is centred on this distance.
  spacing: inside ? -1 : 3,
);

/// Everything a pointer, a keyboard or a screen reader can press.
///
/// The name is explicit and the child silent: macOS VoiceOver drops the text
/// of a disabled button otherwise.
class Pressable extends StatelessWidget {
  const Pressable({
    super.key,
    required this.label,
    required this.onPress,
    required this.builder,
    this.radius = AppRadius.sm,
    this.ringInside = false,
    this.bounce = true,
    this.button = true,
    this.checked,
    this.exclusive,
    this.expanded,
    this.selected = false,
    this.role,
    this.autofocus = false,
    this.focusNode,
  });

  final String label;

  /// Null means disabled.
  final VoidCallback? onPress;
  final Widget Function(BuildContext context, PressState state) builder;
  final double radius;
  final bool ringInside, bounce, button;
  final bool? checked, exclusive, expanded;
  final bool selected;
  final SemanticsRole? role;
  final bool autofocus;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    Widget build(BuildContext context, Set<FTappableVariant> variants, _) =>
        builder(
          context,
          variants.contains(FTappableVariant.disabled)
              ? PressState.disabled
              : variants.contains(FTappableVariant.pressed)
              ? PressState.pressed
              : variants.contains(FTappableVariant.hovered)
              ? PressState.hovered
              : PressState.idle,
        );
    return FTappable(
      style: FTappableStyleDelta.delta(
        cursor: FVariants.all(
          onPress == null ? MouseCursor.defer : SystemMouseCursors.click,
        ),
        motion: bounce && !AppMotion.reduced(context)
            ? const FTappableMotionDelta.context()
            : FTappableMotion.none,
      ),
      focusedOutlineStyle: focusRing(context, radius, inside: ringInside),
      semanticsLabel: label,
      semanticsButton: button,
      semanticsChecked: checked,
      semanticsInMutuallyExclusiveGroup: exclusive,
      semanticsExpanded: expanded,
      semanticsRole: role,
      excludeSemantics: true,
      selected: selected,
      autofocus: autofocus,
      focusNode: focusNode,
      behavior: HitTestBehavior.opaque,
      shortcuts: _activate,
      onPress: onPress,
      builder: build,
    );
  }
}

enum PressState { idle, hovered, pressed, disabled }

/// Android asks for 48 to touch; the control stays 44 to see.
EdgeInsets touchSlop(BuildContext context) =>
    context.platformVariant == FPlatformVariant.android
    ? const EdgeInsets.all(2)
    : EdgeInsets.zero;

enum ButtonRank {
  /// The main action. At most one per section or card.
  primary,
  secondary,

  /// Text or icon only.
  ghost,

  /// Ask with `confirm` before work that cannot be undone.
  danger,
}

AppDecoration _buttonLook(
  AppPalette palette,
  ButtonRank rank,
  PressState state,
  double radius, {
  required bool busy,
  bool toggled = false,
}) {
  final hovered = state == PressState.hovered;
  final pressed = state == PressState.pressed;
  if (state == PressState.disabled && !busy) {
    return AppDecoration(
      color: rank == ButtonRank.ghost ? null : palette.control,
      radius: radius,
    );
  }
  if (toggled) {
    return AppDecoration(gradient: palette.softFill, radius: radius);
  }
  return switch (rank) {
    ButtonRank.primary => AppDecoration(
      gradient: pressed
          ? AppPalette.accentFillPress
          : hovered
          ? AppPalette.accentFillHover
          : AppPalette.accentFill,
      highlight: AppPalette.accentLight,
      shadows: palette.shadowAccent,
      radius: radius,
    ),
    ButtonRank.secondary when palette.tinted => AppDecoration(
      color: palette.tint,
      gradient: hovered
          ? (palette.hover, palette.hover)
          : pressed
          ? (palette.control, palette.control)
          : null,
      highlight: palette.highlight,
      radius: radius,
    ),
    ButtonRank.secondary => AppDecoration(
      color: pressed
          ? palette.controlPress
          : hovered
          ? palette.controlHover
          : palette.control,
      radius: radius,
    ),
    ButtonRank.ghost => AppDecoration(
      color: pressed
          ? palette.control
          : hovered
          ? palette.hover
          : null,
      radius: radius,
    ),
    ButtonRank.danger => AppDecoration(
      color: pressed || hovered ? palette.errorSoftHover : palette.errorSoft,
      radius: radius,
    ),
  };
}

Color _buttonInk(AppPalette palette, ButtonRank rank) => switch (rank) {
  ButtonRank.primary => AppPalette.onAccent,
  ButtonRank.danger => palette.error,
  ButtonRank.secondary || ButtonRank.ghost => palette.ink,
};

class AppButton extends StatelessWidget {
  const AppButton(
    this.label, {
    super.key,
    this.rank = ButtonRank.secondary,
    this.icon,
    this.iconEnd,
    this.iconColor,
    this.busy = false,
    this.small = false,
    this.block = false,
    this.autofocus = false,
    this.semanticsLabel,
    required this.onPress,
  });

  final String label;
  final ButtonRank rank;
  final IconData? icon;

  /// For a button that opens something: a chevron.
  final IconData? iconEnd;

  /// Replaces the colour of [icon], for the star button.
  final Color? iconColor;

  /// Shows a spinner and takes no press, but keeps its colours.
  final bool busy;

  /// 24 high on pointer platforms. Touch keeps 44.
  final bool small;

  /// As wide as its parent. For phones only.
  final bool block;
  final bool autofocus;

  /// When [label] alone does not say what the button does.
  final String? semanticsLabel;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final tiny = small && !density.isTouch;
    final radius = tiny ? AppRadius.xs : density.controlRadius;
    final iconSize = tiny ? AppIconSize.small : density.icon;
    return Pressable(
      label: semanticsLabel ?? label,
      onPress: busy ? null : onPress,
      radius: radius,
      autofocus: autofocus,
      builder: (context, state) {
        final off = state == PressState.disabled && !busy;
        final ink = off ? palette.unselected : _buttonInk(palette, rank);
        return Padding(
          padding: touchSlop(context),
          child: AnimatedContainer(
            duration: AppMotion.of(context, AppMotion.fast),
            curve: AppMotion.ease,
            constraints: BoxConstraints(minHeight: tiny ? 24 : density.control),
            padding: EdgeInsets.symmetric(
              horizontal: tiny
                  ? AppSpace.s8
                  : density.isTouch
                  ? AppSpace.s16
                  : AppSpace.s12,
            ),
            decoration: _buttonLook(palette, rank, state, radius, busy: busy),
            child: Row(
              mainAxisSize: block ? MainAxisSize.max : MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: AppSpace.s8,
              children: [
                if (busy)
                  Spinner(size: iconSize, color: ink)
                else if (icon case final icon?)
                  Icon(
                    icon,
                    size: iconSize,
                    color: off ? ink : iconColor ?? ink,
                  ),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: (tiny ? AppType.label : AppType.strong).copyWith(
                      color: ink,
                    ),
                  ),
                ),
                if (iconEnd case final icon?)
                  Icon(icon, size: iconSize, color: ink),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// A square button with an icon. [label] is its tooltip and its name.
class AppIconButton extends StatelessWidget {
  const AppIconButton(
    this.icon, {
    super.key,
    required this.label,
    this.rank = ButtonRank.ghost,
    this.small = false,
    this.busy = false,
    this.toggled,
    this.expanded,
    this.color,
    this.badge,
    this.focusNode,
    required this.onPress,
  });

  final IconData icon;
  final String label;
  final ButtonRank rank;

  /// 24 on pointer platforms. Touch keeps 44.
  final bool small;
  final bool busy;

  /// Set for a button that stays on or off.
  final bool? toggled;

  /// Set for a button that opens a menu.
  final bool? expanded;

  /// Replaces the icon colour, for the star button.
  final Color? color;

  /// In the top right corner. Say what it means in [label].
  final Widget? badge;
  final FocusNode? focusNode;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final tiny = small && !density.isTouch;
    final radius = tiny ? AppRadius.xs : density.controlRadius;
    final size = tiny ? 24.0 : density.control;
    final iconSize = small ? AppIconSize.small : AppIconSize.normal;
    return FTooltip(
      tipBuilder: (context, _) => Text(label),
      child: MergeSemantics(
        child: Semantics(
          toggled: toggled,
          child: Pressable(
            label: label,
            onPress: busy ? null : onPress,
            radius: radius,
            expanded: expanded,
            focusNode: focusNode,
            builder: (context, state) {
              final ink = state == PressState.disabled && !busy
                  ? palette.unselected
                  : toggled == true
                  ? palette.onAccentSoft
                  : color ??
                        (rank == ButtonRank.ghost && state == PressState.idle
                            ? palette.muted
                            : _buttonInk(palette, rank));
              final button = AnimatedContainer(
                duration: AppMotion.of(context, AppMotion.fast),
                curve: AppMotion.ease,
                width: size,
                height: size,
                alignment: Alignment.center,
                decoration: _buttonLook(
                  palette,
                  rank,
                  state,
                  radius,
                  busy: busy,
                  toggled: toggled ?? false,
                ),
                child: busy
                    ? Spinner(size: iconSize, color: ink)
                    : Icon(icon, size: iconSize, color: ink),
              );
              return Padding(
                padding: touchSlop(context),
                child: badge == null
                    ? button
                    : Stack(
                        children: [
                          button,
                          Positioned(top: 2, right: 2, child: badge!),
                        ],
                      ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// On or off. [label] is the name for screen readers; the row shows it.
class AppSwitch extends StatelessWidget {
  const AppSwitch({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final bool value;

  /// Null means disabled.
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final touch = AppDensity.of(context).isTouch;
    final size = touch ? const Size(52, 32) : const Size(40, 24);
    // Off: a small outlined dot. On: a white thumb, larger on touch.
    final thumb = touch ? (value ? 24.0 : 20.0) : 16.0;
    final inset = (size.height - thumb) / 2;
    final duration = AppMotion.of(context, AppMotion.mid);
    return MergeSemantics(
      child: Semantics(
        toggled: value,
        child: Pressable(
          label: label,
          button: false,
          bounce: false,
          radius: AppRadius.full,
          onPress: onChanged == null ? null : () => onChanged!(!value),
          builder: (context, state) => SizedBox(
            width: size.width,
            height: touch ? 48 : 32,
            child: Center(
              child: Opacity(
                opacity: state == PressState.disabled ? .4 : 1,
                child: AnimatedContainer(
                  duration: duration,
                  curve: AppMotion.ease,
                  width: size.width,
                  height: size.height,
                  // The border must not push the thumb.
                  padding: EdgeInsets.zero,
                  decoration: AppDecoration(
                    gradient: value ? AppPalette.accentFill : null,
                    radius: AppRadius.full,
                  ),
                  foregroundDecoration: AppDecoration(
                    border: value ? null : palette.controlBorder,
                    radius: AppRadius.full,
                  ),
                  child: AnimatedAlign(
                    duration: duration,
                    curve: AppMotion.settle,
                    alignment: value
                        ? Alignment.centerRight
                        : Alignment.centerLeft,
                    child: AnimatedContainer(
                      duration: duration,
                      curve: AppMotion.ease,
                      width: thumb,
                      height: thumb,
                      margin: EdgeInsets.symmetric(horizontal: inset),
                      decoration: AppDecoration(
                        color: value
                            ? AppPalette.onAccent
                            : palette.controlBorder,
                        shadows: value ? palette.shadowThumb : const [],
                        radius: AppRadius.full,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A line with a box to tick, for lists in dialogs.
class AppCheckbox extends StatelessWidget {
  const AppCheckbox({
    super.key,
    required this.label,
    this.description,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String? description;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    return Pressable(
      label: [label, ?description].join('，'),
      button: false,
      bounce: false,
      checked: value,
      radius: AppRadius.xs,
      onPress: onChanged == null ? null : () => onChanged!(!value),
      builder: (context, state) => ConstrainedBox(
        constraints: BoxConstraints(minHeight: density.row),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
          child: Row(
            spacing: AppSpace.s12,
            children: [
              Container(
                width: 20,
                height: 20,
                alignment: Alignment.center,
                padding: EdgeInsets.zero,
                decoration: AppDecoration(
                  gradient: value ? AppPalette.accentFill : null,
                  color: state == PressState.hovered ? palette.hover : null,
                  border: value ? null : palette.controlBorder,
                  radius: AppRadius.xs,
                ),
                child: value
                    ? const Icon(
                        AppIcons.check,
                        size: AppIconSize.small,
                        color: AppPalette.onAccent,
                      )
                    : null,
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: density.labelStyle.copyWith(
                        color: state == PressState.disabled
                            ? palette.unselected
                            : palette.ink,
                      ),
                    ),
                    if (description case final text?)
                      Text(
                        text,
                        style: AppType.caption.copyWith(color: palette.muted),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Two to four short options that exclude each other. For more, use
/// `AppSelect`.
class Segmented<T extends Object> extends StatelessWidget {
  const Segmented({
    super.key,
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.icons = const {},
    this.full = false,
  });

  /// The name of the whole group for screen readers.
  final String label;
  final Map<T, String> options;
  final T? value;

  /// Null means disabled.
  final ValueChanged<T>? onChanged;
  final Map<T, IconData> icons;

  /// Fills the width with equal parts.
  final bool full;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final keys = options.keys.toList();
    final index = keys.indexWhere((key) => key == value);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: label,
      child: RadioGroup<T>(
        groupValue: value,
        onChanged: (next) {
          if (next != null) onChanged?.call(next);
        },
        child: Container(
          // Grows with the text size of the system.
          height: math.max(
            density.control,
            MediaQuery.textScalerOf(context).scale(20) + 12,
          ),
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.s4),
          decoration: AppDecoration(
            color: palette.tinted ? palette.tint : palette.control,
            radius: density.controlRadius,
          ),
          child: TweenAnimationBuilder<double>(
            tween: Tween(end: index.toDouble()),
            duration: AppMotion.of(context, AppMotion.mid),
            curve: AppMotion.settle,
            builder: (context, position, _) => _SegmentRow(
              full: full,
              position: index < 0 ? null : position,
              thumb: AppDecoration(
                color: palette.thumbFill,
                highlight: palette.highlight,
                shadows: palette.shadowThumb,
                radius: density.thumbRadius,
              ),
              children: [
                for (final key in keys)
                  _SegmentSlot(
                    key: ValueKey(key),
                    full: full,
                    child: _Segment<T>(
                      value: key,
                      label: options[key]!,
                      icon: icons[key],
                      selected: key == value,
                      enabled: onChanged != null,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SegmentSlot extends Flexible {
  const _SegmentSlot({super.key, required bool full, required super.child})
    : super(fit: full ? FlexFit.tight : FlexFit.loose);
}

/// A row that paints the thumb below its children. [position] counts in
/// children and may lie between two of them.
class _SegmentRow extends Row {
  const _SegmentRow({
    required bool full,
    required this.position,
    required this.thumb,
    super.children,
  }) : super(mainAxisSize: full ? MainAxisSize.max : MainAxisSize.min);
  final double? position;
  final AppDecoration thumb;

  @override
  RenderFlex createRenderObject(BuildContext context) => _RenderSegments(
    position,
    thumb,
    mainAxisSize: mainAxisSize,
    textDirection: getEffectiveTextDirection(context),
  );

  @override
  void updateRenderObject(BuildContext context, _RenderSegments renderObject) {
    super.updateRenderObject(context, renderObject);
    renderObject.update(position, thumb);
  }
}

class _RenderSegments extends RenderFlex {
  _RenderSegments(
    this._position,
    this._thumb, {
    super.mainAxisSize,
    super.textDirection,
  });
  double? _position;
  AppDecoration _thumb;

  void update(double? position, AppDecoration thumb) {
    if (position == _position && thumb == _thumb) return;
    _position = position;
    _thumb = thumb;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final segments = getChildrenAsList();
    if (_position case final value? when segments.isNotEmpty) {
      final position = value.clamp(-.1, segments.length - .9);
      Rect slot(int index) {
        final child = segments[index.clamp(0, segments.length - 1)];
        final data = child.parentData! as FlexParentData;
        return Rect.fromLTWH(data.offset.dx, 0, child.size.width, size.height);
      }

      // The curve overshoots: the last pair is extended past its end.
      final low = position.floor().clamp(0, segments.length - 1);
      final from = low == segments.length - 1 && low > 0 ? low - 1 : low;
      final rect = Rect.lerp(slot(from), slot(from + 1), position - from)!;
      final box = Rect.fromLTRB(
        rect.left,
        AppSpace.s4,
        rect.right,
        size.height - AppSpace.s4,
      ).shift(offset);
      final painter = _thumb.createBoxPainter();
      painter.paint(
        context.canvas,
        box.topLeft,
        ImageConfiguration(size: box.size),
      );
      painter.dispose();
    }
    super.paint(context, offset);
  }
}

class _Segment<T extends Object> extends StatefulWidget {
  const _Segment({
    required this.value,
    required this.label,
    required this.icon,
    required this.selected,
    required this.enabled,
  });
  final T value;
  final String label;
  final IconData? icon;
  final bool selected, enabled;

  @override
  State<_Segment<T>> createState() => _SegmentState<T>();
}

class _SegmentState<T extends Object> extends State<_Segment<T>>
    with RadioClient<T> {
  @override
  final focusNode = FocusNode();
  @override
  bool get tristate => false;
  @override
  T get radioValue => widget.value;
  @override
  bool get enabled => widget.enabled;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    registry = RadioGroup.maybeOf<T>(context);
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
    return Pressable(
      label: widget.label,
      button: false,
      bounce: false,
      checked: widget.selected,
      exclusive: true,
      radius: AppDensity.of(context).controlRadius,
      focusNode: focusNode,
      onPress: widget.enabled
          ? () {
              if (!widget.selected) registry?.onChanged(widget.value);
            }
          : null,
      builder: (context, state) {
        final ink = !widget.enabled
            ? palette.unselected
            // Muted text is too weak on the brightest part of a hero card, and
            // on glass above a white preview.
            : widget.selected || state != PressState.idle || !palette.plain
            ? palette.ink
            : palette.muted;
        return ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: 48,
            minHeight: double.infinity,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpace.s12),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: AppSpace.s4,
              children: [
                if (widget.icon case final icon?)
                  Icon(icon, size: AppIconSize.small, color: ink),
                Flexible(
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      // Holds the bold width, so that no choice moves text.
                      Visibility.maintain(
                        visible: false,
                        child: Text(
                          widget.label,
                          maxLines: 1,
                          softWrap: false,
                          style: AppType.strong,
                        ),
                      ),
                      Text(
                        widget.label,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: (widget.selected ? AppType.strong : AppType.body)
                            .copyWith(color: ink),
                      ),
                    ],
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

/// A filter that is on or off, in a [Wrap] with its neighbours.
class AppFilterChip extends StatelessWidget {
  const AppFilterChip({
    super.key,
    required this.label,
    this.icon,
    required this.selected,
    required this.onChanged,
  });

  final String label;
  final IconData? icon;
  final bool selected;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final touch = AppDensity.of(context).isTouch;
    return MergeSemantics(
      child: Semantics(
        toggled: selected,
        child: Pressable(
          label: label,
          radius: AppRadius.full,
          onPress: onChanged == null ? null : () => onChanged!(!selected),
          builder: (context, state) {
            final ink = state == PressState.disabled
                ? palette.unselected
                : selected
                ? palette.onAccentSoft
                : palette.ink;
            return ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: touch ? 48 : 0,
                minHeight: touch ? 48 : 32,
              ),
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: AnimatedContainer(
                  duration: AppMotion.of(context, AppMotion.fast),
                  curve: AppMotion.ease,
                  constraints: BoxConstraints(minHeight: touch ? 40 : 32),
                  padding: EdgeInsets.only(
                    left: AppSpace.s12 - (selected ? 4 : 0) + (touch ? 4 : 0),
                    right: touch ? AppSpace.s16 : AppSpace.s12,
                  ),
                  decoration: AppDecoration(
                    gradient: selected ? palette.softFill : null,
                    color: state == PressState.hovered && !selected
                        ? palette.hover
                        : null,
                    // Transparent, not absent: the size stays.
                    border: selected
                        ? const Color(0x00000000)
                        : palette.controlBorder,
                    radius: AppRadius.full,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: AppSpace.s4,
                    children: [
                      if (selected)
                        Icon(
                          AppIcons.check,
                          size: AppIconSize.small,
                          color: ink,
                        ),
                      if (icon case final icon?)
                        Icon(icon, size: AppIconSize.small, color: ink),
                      Flexible(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: (selected ? AppType.strong : AppType.body)
                              .copyWith(color: ink),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
