import 'package:flutter/widgets.dart';

/// Width classes of the App window: the sidebar counts, the device does not.
enum WidthClass {
  /// Below 600: bottom navigation, one column, margin 16.
  compact,

  /// 600 to 839: icon rail, one column, margin 24.
  medium,

  /// 840 to 1199: sidebar, columns side by side, margin 24.
  expanded,

  /// 1200 and up: as [expanded] with margin 32.
  large;

  static WidthClass of(BuildContext context) =>
      WidthClass.from(MediaQuery.sizeOf(context).width);

  static WidthClass from(double width) => switch (width) {
    < 600 => compact,
    < 840 => medium,
    < 1200 => expanded,
    _ => large,
  };

  /// Space between the content and the edge of the page area.
  double get margin => switch (this) {
    compact => 16,
    medium || expanded => 24,
    large => 32,
  };

  /// Space between the columns of the page.
  double get gutter => this == large ? 24 : 16;

  bool operator >=(WidthClass other) => index >= other.index;
}
