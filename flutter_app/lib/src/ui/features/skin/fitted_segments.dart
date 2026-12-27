import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../components/components.dart';

/// [Segmented] that never cuts a name. It gives every option the same share of
/// the room, also when a name needs more than that. Here each one is as wide as
/// its name then, and all get smaller only when that is too wide as well.
class FittedSegments<T extends Object> extends StatelessWidget {
  const FittedSegments({
    super.key,
    required this.label,
    required this.options,
    required this.value,
    required this.onChanged,
    this.full = false,
  });
  final String label;
  final Map<T, String> options;
  final T? value;
  final ValueChanged<T>? onChanged;

  /// Fills the width with equal parts where every name fits into its part.
  final bool full;

  /// The parts of [names] in a [Segmented], with the room around each name.
  static List<double> _parts(BuildContext context, Iterable<String> names) {
    final style = DefaultTextStyle.of(context).style.merge(AppType.strong);
    final scaler = MediaQuery.textScalerOf(context);
    return [
      for (final name in names)
        math.max(
          48,
          TextPainter.computeWidth(
                text: TextSpan(text: name, style: style),
                textDirection: TextDirection.ltr,
                textScaler: scaler,
              ) +
              AppSpace.s12 * 2,
        ),
    ];
  }

  /// Around all of them.
  static const _ends = AppSpace.s4 * 2;

  /// Whether [names] have room at the end of a [SettingTile] that is [width]
  /// wide, with [beside] for a button in front of them. Elsewhere they belong
  /// below the label. A tenth smaller than usual still counts as room.
  static bool fitTile(
    BuildContext context,
    double width,
    Iterable<String> names, {
    double beside = 0,
  }) =>
      // The tile gives its control 70 % of the line.
      (width - AppSpace.s16 * 2) * .7 >=
      (_parts(context, names).reduce((a, b) => a + b) + _ends + beside) * .9;

  Widget _segments({required bool full}) => Segmented<T>(
    label: label,
    full: full,
    options: options,
    value: value,
    onChanged: onChanged,
  );

  @override
  Widget build(BuildContext context) {
    // Without a limit around it, it takes the width of its names.
    final fitted = FittedBox(
      fit: BoxFit.scaleDown,
      child: _segments(full: false),
    );
    if (!full) return fitted;
    final parts = _parts(context, options.values);
    final equal = parts.reduce(math.max) * parts.length + _ends;
    return LayoutBuilder(
      builder: (context, box) =>
          box.maxWidth >= equal ? _segments(full: true) : fitted,
    );
  }
}
