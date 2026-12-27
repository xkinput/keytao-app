import 'dart:math' as math;

import 'package:flutter/foundation.dart' show precisionErrorTolerance;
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
    this.toggled,
    this.mixed,
    this.selected = false,
    this.role,
    this.container = true,
    this.touchEnabled,
    this.autofocus = false,
    this.focusNode,
  });

  final String label;

  /// Null means disabled.
  final VoidCallback? onPress;
  final Widget Function(BuildContext context, PressState state) builder;
  final double radius;
  final bool ringInside, bounce, button;
  final bool? checked, exclusive, expanded, toggled, mixed;
  final bool selected;
  final SemanticsRole? role;

  /// Whether this is a node of its own for screen readers. False inside a
  /// `Semantics` with `container: true` that adds something to it.
  final bool container;

  /// Overrides whether Android touch probing treats this control as enabled.
  final bool? touchEnabled;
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
    final tappable = FTappable(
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
      semanticsContainer: false,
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
    return TouchSemantics(
      container: container,
      properties: SemanticsProperties(toggled: toggled, mixed: mixed),
      child: TouchTarget(
        enabled: touchEnabled ?? onPress != null,
        child: tappable,
      ),
    );
  }
}

enum PressState { idle, hovered, pressed, disabled }

/// Minimum Android touch target size, kept outside layout via [AndroidTouchScope].
const _minTouchTarget = 48.0;

bool _isAndroid(BuildContext context) =>
    context.platformVariant == FPlatformVariant.android;

/// Kept as zero while feature branches still call it; Android touch padding moved to the root probe.
EdgeInsets touchSlop(BuildContext context) => EdgeInsets.zero;

/// Root hit-test expander active on Android only, placed above the Navigator.
///
/// Gives every enabled [TouchTarget] a 2 px outer halo without adding pixels to
/// layout, respecting clips, barriers and overlapping layers.
class AndroidTouchScope extends SingleChildRenderObjectWidget {
  const AndroidTouchScope({super.key, required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderAndroidTouchScope();
}

class _RenderAndroidTouchScope extends RenderProxyBox {
  static const _probes = [
    Offset(-2, 0),
    Offset(2, 0),
    Offset(0, -2),
    Offset(0, 2),
    Offset(-2, -2),
    Offset(2, -2),
    Offset(-2, 2),
    Offset(2, 2),
  ];

  static _RenderTouchMarker? _firstMarker(BoxHitTestResult result) {
    for (final entry in result.path) {
      if (entry.target case final _RenderTouchMarker marker) return marker;
    }
    return null;
  }

  /// True when [inner] is nested inside [outer] or painted on top of [outer] in
  /// a common [RenderStack] where their bounds overlap (such as a button or
  /// checkbox laid over a tappable row).
  static bool _isOverlaidOn(RenderBox inner, RenderBox outer) {
    if (identical(inner, outer)) return false;
    final outerPath = <RenderObject>[];
    for (RenderObject? cur = outer; cur != null; cur = cur.parent) {
      outerPath.add(cur);
    }
    final outerSet = outerPath.toSet();
    RenderObject? prevInner;
    RenderObject? lca;
    for (RenderObject? cur = inner; cur != null; cur = cur.parent) {
      if (outerSet.contains(cur)) {
        lca = cur;
        break;
      }
      prevInner = cur;
    }
    if (lca == null) return false;
    if (identical(lca, outer)) return true;
    if (lca is! RenderStack || prevInner is! RenderBox) return false;
    final outerIndex = outerPath.indexOf(lca);
    if (outerIndex <= 0) return false;
    final prevOuter = outerPath[outerIndex - 1];
    if (prevOuter is! RenderBox) return false;
    // prevInner must be painted after (above) prevOuter in the stack.
    var above = false;
    for (RenderBox? child = lca.childAfter(prevOuter);
        child != null;
        child = lca.childAfter(child)) {
      if (identical(child, prevInner)) {
        above = true;
        break;
      }
    }
    if (!above) return false;
    final innerRect = inner.localToGlobal(Offset.zero, ancestor: lca) & inner.size;
    final outerRect = outer.localToGlobal(Offset.zero, ancestor: lca) & outer.size;
    return innerRect.overlaps(outerRect);
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null || !size.contains(position)) return false;

    final normal = BoxHitTestResult();
    final normalHit = child.hitTest(normal, position: position);
    final hitMarker = _firstMarker(normal);

    var bestMarker = hitMarker;
    Offset? bestDelta;
    for (final delta in _probes) {
      final probePos = position + delta;
      if (!size.contains(probePos)) continue;
      final probe = BoxHitTestResult();
      if (!child.hitTest(probe, position: probePos)) continue;
      final marker = _firstMarker(probe);
      if (marker == null || !marker.enabled) continue;
      if (bestMarker == null || _isOverlaidOn(marker, bestMarker)) {
        bestMarker = marker;
        bestDelta = delta;
      }
    }
    if (bestDelta != null) {
      final matched = result.addWithPaintOffset(
        offset: -bestDelta,
        position: position,
        hitTest: (r, pos) => child.hitTest(r, position: pos),
      );
      if (matched) {
        result.add(BoxHitTestEntry(this, position));
        return true;
      }
    }

    if (normalHit) {
      child.hitTest(result, position: position);
      result.add(BoxHitTestEntry(this, position));
      return true;
    }
    if (hitTestSelf(position)) {
      result.add(BoxHitTestEntry(this, position));
      return true;
    }
    return false;
  }
}

/// Marks a control that takes touch so [AndroidTouchScope] can expand its hit
/// area by 2 px on Android. No-op on other platforms.
class TouchTarget extends StatelessWidget {
  const TouchTarget({super.key, required this.enabled, required this.child});

  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      _isAndroid(context) ? _TouchMarker(enabled: enabled, child: child) : child;
}

class _TouchMarker extends SingleChildRenderObjectWidget {
  const _TouchMarker({required this.enabled, required super.child});

  final bool enabled;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderTouchMarker(enabled: enabled);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderTouchMarker renderObject,
  ) => renderObject.enabled = enabled;
}

class _RenderTouchMarker extends RenderProxyBox {
  _RenderTouchMarker({required this.enabled});

  bool enabled;

  @override
  bool hitTestSelf(Offset position) => true;
}

/// Owns a control's semantics node and reports at least 48x48 [semanticBounds]
/// on Android without changing layout size.
class TouchSemantics extends StatelessWidget {
  const TouchSemantics({
    super.key,
    this.properties = const SemanticsProperties(),
    this.container = true,
    this.mergeDescendants = false,
    required this.child,
  });

  final SemanticsProperties properties;
  final bool container;
  final bool mergeDescendants;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final ownsNode = container || mergeDescendants;
    if (!_isAndroid(context) || !ownsNode) {
      final semantics = Semantics.fromProperties(
        container: container,
        properties: properties,
        child: child,
      );
      return mergeDescendants ? MergeSemantics(child: semantics) : semantics;
    }
    return _AndroidTouchSemantics(
      properties: properties,
      container: container,
      mergeDescendants: mergeDescendants,
      child: child,
    );
  }
}

class _AndroidTouchSemantics extends SingleChildRenderObjectWidget {
  const _AndroidTouchSemantics({
    required this.properties,
    required this.container,
    required this.mergeDescendants,
    required super.child,
  });

  final SemanticsProperties properties;
  final bool container;
  final bool mergeDescendants;

  TextDirection? _textDirection(BuildContext context) {
    if (properties.textDirection case final dir?) return dir;
    final needsTextDirection =
        properties.label != null ||
        properties.attributedLabel != null ||
        properties.value != null ||
        properties.attributedValue != null ||
        properties.hint != null ||
        properties.attributedHint != null ||
        properties.tooltip != null ||
        properties.increasedValue != null ||
        properties.attributedIncreasedValue != null ||
        properties.decreasedValue != null ||
        properties.attributedDecreasedValue != null;
    return needsTextDirection ? Directionality.maybeOf(context) : null;
  }

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderAndroidTouchSemantics(
        mergeDescendants,
        properties: properties,
        container: container,
        textDirection: _textDirection(context),
      );

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderAndroidTouchSemantics renderObject,
  ) {
    renderObject
      ..container = container
      ..mergeDescendants = mergeDescendants
      ..properties = properties
      ..textDirection = _textDirection(context);
  }
}

class _RenderAndroidTouchSemantics extends RenderSemanticsAnnotations {
  _RenderAndroidTouchSemantics(
    this._mergeDescendants, {
    required super.properties,
    super.container,
    super.textDirection,
  });

  bool _mergeDescendants;
  set mergeDescendants(bool value) {
    if (value == _mergeDescendants) return;
    _mergeDescendants = value;
    markNeedsSemanticsUpdate();
  }

  @override
  Rect get semanticBounds {
    if (size.isEmpty) return super.semanticBounds;
    final dx = math.max(0.0, (_minTouchTarget - size.width) / 2);
    final dy = math.max(0.0, (_minTouchTarget - size.height) / 2);
    return Rect.fromLTRB(-dx, -dy, size.width + dx, size.height + dy);
  }

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    if (_mergeDescendants) {
      config
        ..isSemanticBoundary = true
        ..isMergingSemanticsOfDescendants = true;
    }
  }
}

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
      color: switch (rank) {
        ButtonRank.ghost => null,
        ButtonRank.secondary when palette.tinted => palette.tint,
        _ => palette.control,
      },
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
    this.focusNode,
    this.expanded,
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
  final FocusNode? focusNode;

  /// Set for a button that opens a menu. Give it the node of the [AppMenu].
  final bool? expanded;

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
      focusNode: focusNode,
      expanded: expanded,
      builder: (context, state) {
        final off = state == PressState.disabled && !busy;
        final ink = off ? palette.unselected : _buttonInk(palette, rank);
        return AnimatedContainer(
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
    // One node with the long press of the tooltip.
    return TouchSemantics(
      child: FTooltip(
        // A long press on a button with a menu opens the menu.
        longPress: expanded == null ? null : false,
        // The button has the same name.
        tipBuilder: (context, _) => ExcludeSemantics(child: Text(label)),
        child: Pressable(
          label: label,
          container: false,
          toggled: toggled,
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
                      (rank == ButtonRank.ghost &&
                              (state == PressState.idle || busy)
                          ? palette.mutedControl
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
            return badge == null
                ? button
                : Stack(
                    children: [
                      button,
                      Positioned(top: 2, right: 2, child: badge!),
                    ],
                  );
          },
        ),
      ),
    );
  }
}

/// On or off. [label] is the name for screen readers; the row shows it.
class AppSwitch extends StatefulWidget {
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
  State<AppSwitch> createState() => _AppSwitchState();
}

class _AppSwitchState extends State<AppSwitch> {
  late final FocusNode _focus = FocusNode(debugLabel: 'AppSwitch')
    ..addListener(() {
      if (_held && !_focus.hasFocus) setState(() => _held = false);
    });

  /// Off since it has the focus, such as while its change is saved. A control
  /// that is off gives the focus away otherwise.
  bool _held = false;

  @override
  void didUpdateWidget(AppSwitch old) {
    super.didUpdateWidget(old);
    _held = widget.onChanged == null && _focus.hasFocus;
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppSwitch(:label, :value, :onChanged) = widget;
    final palette = AppPalette.of(context);
    final touch = AppDensity.of(context).isTouch;
    final size = touch ? const Size(52, 32) : const Size(40, 24);
    // Off: a small outlined dot. On: a white thumb, larger on touch.
    final thumb = touch ? (value ? 24.0 : 20.0) : 16.0;
    final inset = (size.height - thumb) / 2;
    final duration = AppMotion.of(context, AppMotion.mid);
    return TouchSemantics(
      properties: SemanticsProperties(
        toggled: value,
        label: _held ? label : null,
        enabled: _held ? false : null,
        focused: _held ? true : null,
      ),
      child: ExcludeSemantics(
        excluding: _held,
        child: Pressable(
          label: label,
          container: false,
          touchEnabled: onChanged != null,
          button: false,
          bounce: false,
          radius: AppRadius.full,
          focusNode: _focus,
          onPress: onChanged == null
              ? (_held ? () {} : null)
              : () => onChanged(!value),
          builder: (context, state) => SizedBox(
            width: size.width,
            height: touch ? 48 : 32,
            child: Center(
              child: Opacity(
                opacity: onChanged == null ? .4 : 1,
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
    this.mixed = false,
    required this.onChanged,
  });

  final String label;
  final String? description;
  final bool value;

  /// Some of what the line stands for is ticked, but not all. The next press
  /// ticks all if [value] is false.
  final bool mixed;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final on = value || mixed;
    return Pressable(
      label: [label, ?description].join('，'),
      mixed: mixed ? true : null,
      button: false,
      bounce: false,
      checked: mixed ? null : value,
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
                  gradient: on ? AppPalette.accentFill : null,
                  color: state == PressState.hovered ? palette.hover : null,
                  border: on ? null : palette.controlBorder,
                  radius: AppRadius.xs,
                ),
                child: on
                    ? Icon(
                        mixed ? AppIcons.minus : AppIcons.check,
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
/// `AppSelect`. Takes more lines where one is too narrow for the names.
class Segmented<T extends Object> extends StatelessWidget {
  const Segmented({
    super.key,
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.icons = const {},
    this.disabled = const {},
    this.full = false,
  });

  /// The name of the whole group for screen readers.
  final String label;
  final Map<T, String> options;
  final T? value;

  /// Null means disabled.
  final ValueChanged<T>? onChanged;
  final Map<T, IconData> icons;

  /// Options that cannot be chosen now.
  final Set<T> disabled;

  /// Fills the width.
  final bool full;

  /// How wide options with these [names] are on one line.
  static double widthOf(BuildContext context, Iterable<String> names) {
    final style = DefaultTextStyle.of(context).style.merge(AppType.strong);
    return _RenderSegmentTray._ends +
        _RenderSegmentTray._sum([
          for (final name in names)
            AppSpace.s12 * 2 +
                TextPainter.computeMaxIntrinsicWidth(
                  text: TextSpan(text: name, style: style),
                  textDirection: Directionality.of(context),
                  textScaler: MediaQuery.textScalerOf(context),
                ).ceilToDouble(),
        ]);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final density = AppDensity.of(context);
    final keys = options.keys.toList();
    final index = keys.indexWhere((key) => key == value);
    final children = [
      for (final key in keys)
        _Segment<T>(
          key: ValueKey(key),
          value: key,
          label: options[key]!,
          icon: icons[key],
          selected: key == value,
          enabled: onChanged != null && !disabled.contains(key),
        ),
    ];
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: label,
      child: RadioGroup<T>(
        groupValue: value,
        onChanged: (next) {
          if (next != null) onChanged?.call(next);
        },
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: index.toDouble()),
          duration: AppMotion.of(context, AppMotion.mid),
          curve: AppMotion.settle,
          builder: (context, position, _) => _SegmentTray(
            // Grows with the text size of the system.
            lineHeight: math.max(
              density.control,
              MediaQuery.textScalerOf(context).scale(20) + 12,
            ),
            full: full,
            position: index < 0 ? null : position,
            tray: AppDecoration(
              color: palette.tinted ? palette.tint : palette.control,
              radius: density.controlRadius,
            ),
            thumb: AppDecoration(
              color: palette.thumbFill,
              highlight: palette.highlight,
              shadows: palette.shadowThumb,
              radius: density.thumbRadius,
            ),
            children: children,
          ),
        ),
      ),
    );
  }
}

/// The options side by side, each at least as wide as its name, on as many
/// lines as that takes. Paints the tray and the thumb below them. [position]
/// counts in children and may lie between two of them.
class _SegmentTray extends MultiChildRenderObjectWidget {
  const _SegmentTray({
    required this.lineHeight,
    required this.full,
    required this.position,
    required this.tray,
    required this.thumb,
    super.children,
  });
  final double lineHeight;
  final bool full;
  final double? position;
  final AppDecoration tray, thumb;

  @override
  _RenderSegmentTray createRenderObject(BuildContext context) =>
      _RenderSegmentTray(this);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderSegmentTray renderObject,
  ) => renderObject.look = this;
}

class _SegmentPlace extends ContainerBoxParentData<RenderBox> {}

class _RenderSegmentTray extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _SegmentPlace>,
        RenderBoxContainerDefaultsMixin<RenderBox, _SegmentPlace> {
  _RenderSegmentTray(this._look);

  _SegmentTray _look;
  set look(_SegmentTray value) {
    final old = _look;
    _look = value;
    if (value.lineHeight != old.lineHeight || value.full != old.full) {
      markNeedsLayout();
    } else if (value.position != old.position ||
        value.tray != old.tray ||
        value.thumb != old.thumb) {
      markNeedsPaint();
    }
  }

  static const _ends = AppSpace.s4 * 2;

  /// The options of one line with names of these widths: each takes 48 at
  /// least, with the end of the tray beside it.
  static List<double> _widths(List<double> names) => [
    for (final (index, name) in names.indexed)
      math.max(
        48 -
            (index == 0 ? _ends / 2 : 0) -
            (index == names.length - 1 ? _ends / 2 : 0),
        name,
      ),
  ];

  static double _sum(List<double> names) =>
      _widths(names).reduce((a, b) => a + b);

  double get _line => _look.lineHeight;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _SegmentPlace) child.parentData = _SegmentPlace();
  }

  (Size, List<Rect>) _arrange(double maxWidth) {
    final lines = <List<double>>[];
    final room = maxWidth - _ends;
    for (final child in getChildrenAsList()) {
      final name = math.min(child.getMaxIntrinsicWidth(double.infinity), room);
      if (lines.isEmpty ||
          _sum([...lines.last, name]) > room + precisionErrorTolerance) {
        lines.add([]);
      }
      lines.last.add(name);
    }
    final fill = maxWidth.isFinite && (_look.full || lines.length > 1);
    final width = fill ? maxWidth : lines.map(_sum).reduce(math.max) + _ends;
    final places = <Rect>[];
    for (final (index, names) in lines.indexed) {
      final line = _widths(names);
      final free = width - _ends - _sum(names);
      var left = _ends / 2;
      for (final own in line) {
        // As flex 1 1 auto: what is left goes to all alike.
        final part = own + free / line.length;
        places.add(Rect.fromLTWH(left, index * _line, part, _line));
        left += part;
      }
    }
    return (Size(width, lines.length * _line), places);
  }

  @override
  double computeMinIntrinsicWidth(double height) => getChildrenAsList().fold(
    0,
    (widest, child) =>
        math.max(widest, child.getMaxIntrinsicWidth(double.infinity) + _ends),
  );
  @override
  double computeMaxIntrinsicWidth(double height) =>
      _arrange(double.infinity).$1.width;
  @override
  double computeMinIntrinsicHeight(double width) => _arrange(width).$1.height;
  @override
  double computeMaxIntrinsicHeight(double width) => _arrange(width).$1.height;
  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      constraints.constrain(_arrange(constraints.maxWidth).$1);

  @override
  void performLayout() {
    final (natural, places) = _arrange(constraints.maxWidth);
    size = constraints.constrain(natural);
    for (final (index, child) in getChildrenAsList().indexed) {
      child.layout(BoxConstraints.tight(places[index].size));
      (child.parentData! as _SegmentPlace).offset = places[index].topLeft;
    }
  }

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      defaultComputeDistanceToFirstActualBaseline(baseline);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) {
    void draw(AppDecoration look, Rect rect) => look.createBoxPainter()
      ..paint(
        context.canvas,
        rect.topLeft + offset,
        ImageConfiguration(size: rect.size),
      )
      ..dispose();

    draw(_look.tray, Offset.zero & size);
    final segments = getChildrenAsList();
    if (_look.position case final value? when segments.isNotEmpty) {
      final position = value.clamp(-.1, segments.length - .9);
      Rect slot(int index) {
        final child = segments[index.clamp(0, segments.length - 1)];
        return (child.parentData! as _SegmentPlace).offset & child.size;
      }

      // The curve overshoots: the last pair is extended past its end.
      final low = position.floor().clamp(0, segments.length - 1);
      final from = low == segments.length - 1 && low > 0 ? low - 1 : low;
      final rect = Rect.lerp(slot(from), slot(from + 1), position - from)!;
      draw(
        _look.thumb,
        const EdgeInsets.symmetric(vertical: AppSpace.s4).deflateRect(rect),
      );
    }
    defaultPaint(context, offset);
  }
}

class _Segment<T extends Object> extends StatefulWidget {
  const _Segment({
    super.key,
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
            : widget.selected || state != PressState.idle
            ? palette.ink
            : palette.mutedControl;
        return ConstrainedBox(
          constraints: const BoxConstraints(minHeight: double.infinity),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpace.s12),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              spacing: AppSpace.s4,
              children: [
                if (widget.icon case final icon?)
                  Icon(icon, size: AppIconSize.small, color: ink),
                // Gets smaller only when it is too long for a whole line.
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Stack(
                      alignment: AlignmentDirectional.centerStart,
                      children: [
                        // Holds the bold width, so that no choice moves text.
                        Visibility.maintain(
                          visible: false,
                          child: Text(widget.label, style: AppType.strong),
                        ),
                        Text(
                          widget.label,
                          style:
                              (widget.selected ? AppType.strong : AppType.body)
                                  .copyWith(color: ink),
                        ),
                      ],
                    ),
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
    return Pressable(
      label: label,
      toggled: selected,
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
                    Icon(AppIcons.check, size: AppIconSize.small, color: ink),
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
    );
  }
}
