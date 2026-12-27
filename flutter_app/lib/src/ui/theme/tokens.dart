import 'package:flutter/widgets.dart';
import 'package:forui/forui.dart';

/// Inside a control 4 or 8, between related controls 8 or 12, card padding 16,
/// between groups 24, between page sections 32.
abstract final class AppSpace {
  static const s2 = 2.0;
  static const s4 = 4.0;
  static const s8 = 8.0;
  static const s12 = 12.0;
  static const s16 = 16.0;
  static const s24 = 24.0;
  static const s32 = 32.0;
  static const s48 = 48.0;
}

abstract final class AppRadius {
  /// Badge, checkbox, segmented thumb.
  static const xs = 4.0;

  /// Pointer controls, menu item.
  static const sm = 8.0;

  /// Touch controls, menu, icon tile.
  static const md = 12.0;

  /// Card, list group, stage.
  static const lg = 16.0;

  /// Hero, dialog, sheet, floating navigation.
  static const xl = 24.0;

  /// Switch, dot, avatar, filter chip.
  static const full = 999.0;
}

abstract final class AppIconSize {
  /// Inside pointer controls.
  static const small = 16.0;
  static const normal = 20.0;

  /// Bottom navigation.
  static const large = 24.0;
}

/// Page columns never grow past these widths.
abstract final class AppWidth {
  static const page = 1120.0;
  static const form = 720.0;
}

/// Text styles without a colour or a family: both come from the
/// [DefaultTextStyle] of the App theme.
///
/// Large sizes name their optical size: Flutter does not derive it.
abstract final class AppType {
  static const caption = TextStyle(
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const label = TextStyle(
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const body = TextStyle(
    fontSize: 14,
    height: 20 / 14,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const strong = TextStyle(
    fontSize: 14,
    height: 20 / 14,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const large = TextStyle(
    fontSize: 16,
    height: 24 / 16,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const title = TextStyle(
    fontSize: 16,
    height: 24 / 16,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const pagePhone = TextStyle(
    fontSize: 20,
    height: 28 / 20,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
    fontVariations: [FontVariation('opsz', 20)],
    leadingDistribution: TextLeadingDistribution.even,
  );
  static const page = TextStyle(
    fontSize: 24,
    height: 32 / 24,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
    fontVariations: [FontVariation('opsz', 24)],
    leadingDistribution: TextLeadingDistribution.even,
  );

  /// The name of the current scheme only.
  static const display = TextStyle(
    fontSize: 32,
    height: 40 / 32,
    fontWeight: FontWeight.w700,
    letterSpacing: -.32,
    fontVariations: [FontVariation('opsz', 32)],
    leadingDistribution: TextLeadingDistribution.even,
  );

  /// Goes with [display]: Latin and Chinese on one line would be 41 high.
  static const displayStrut = StrutStyle(
    fontSize: 32,
    height: 40 / 32,
    leadingDistribution: TextLeadingDistribution.even,
    forceStrutHeight: true,
  );

  /// Merge in for numbers that change or stand in columns.
  static const tabular = TextStyle(
    fontFeatures: [FontFeature.tabularFigures()],
  );
}

abstract final class AppMotion {
  /// Press and hover.
  static const fast = Duration(milliseconds: 120);

  /// Menus, segmented thumb, switch.
  static const mid = Duration(milliseconds: 200);

  /// Sheets and pages.
  static const slow = Duration(milliseconds: 280);

  static const ease = Cubic(.2, 0, 0, 1);

  /// Moving selection: ends with a small settle.
  static const settle = Cubic(.3, 1.2, .4, 1);

  /// Scale of a pressed control.
  static const press = .97;

  /// True when the system or the App setting 减少动画 asks for less motion.
  static bool reduced(BuildContext context) =>
      MediaQuery.disableAnimationsOf(context) ||
      MediaQuery.reduceMotionOf(context);

  /// [duration], or zero under reduced motion.
  static Duration of(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;
}

/// Sizes that depend on the pointer or touch platform, never on the width.
enum AppDensity {
  pointer(
    control: 32,
    controlRadius: AppRadius.sm,
    thumbRadius: AppRadius.xs,
    icon: AppIconSize.small,
    row: 40,
    rowTall: 56,
    labelStyle: AppType.body,
  ),
  touch(
    control: 44,
    controlRadius: AppRadius.md,
    thumbRadius: AppRadius.sm,
    icon: AppIconSize.normal,
    row: 48,
    rowTall: 64,
    labelStyle: AppType.large,
  );

  const AppDensity({
    required this.control,
    required this.controlRadius,
    required this.thumbRadius,
    required this.icon,
    required this.row,
    required this.rowTall,
    required this.labelStyle,
  });

  /// Height of buttons, fields, selects and segmented controls.
  final double control;
  final double controlRadius;

  /// Radius of the thumb inside a control.
  final double thumbRadius;

  /// Icon beside a label. Icon buttons use [AppIconSize.normal].
  final double icon;

  /// Row with one line, and with a description.
  final double row, rowTall;

  /// Row labels, menu items and field text.
  final TextStyle labelStyle;

  bool get isTouch => this == touch;

  static AppDensity of(BuildContext context) =>
      context.platformVariant.touch ? touch : pointer;
}
