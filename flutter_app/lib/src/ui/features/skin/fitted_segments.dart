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

  /// What [Segmented] puts around a name and around all of them.
  static const _around = AppSpace.s12 * 2, _ends = AppSpace.s4 * 2;

  double _longest(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.merge(AppType.strong);
    final scaler = MediaQuery.textScalerOf(context);
    var longest = 0.0;
    for (final name in options.values) {
      final text = TextPainter(
        text: TextSpan(text: name, style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
      )..layout();
      if (text.width > longest) longest = text.width;
      text.dispose();
    }
    return longest;
  }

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
    final equal = (_longest(context) + _around) * options.length + _ends;
    return LayoutBuilder(
      builder: (context, box) =>
          box.maxWidth >= equal ? _segments(full: true) : fitted,
    );
  }
}
