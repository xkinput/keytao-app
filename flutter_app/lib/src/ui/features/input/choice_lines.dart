import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';
import '../../components/status.dart' show Spinner;

/// One of a few over the full width: side by side, or from a list where a text
/// would be cut.
class FittingChoice<T extends Object> extends StatelessWidget {
  const FittingChoice({
    super.key,
    required this.label,
    this.showLabel = false,
    required this.options,
    required this.value,
    required this.onChanged,
  });
  final String label;

  /// Also above the texts side by side. The list always shows it.
  final bool showLabel;
  final Map<T, String> options;
  final T value;

  /// Null means disabled.
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final style = DefaultTextStyle.of(context).style.merge(AppType.strong);
      final widest = [
        for (final text in options.values)
          TextPainter.computeMaxIntrinsicWidth(
            text: TextSpan(text: text, style: style),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
          ),
      ].fold(0.0, math.max);
      // A Segmented has 4 at its ends and 12 on both sides of a text.
      if (options.length > 4 ||
          options.length * (widest.ceil() + 24) + 8 > box.maxWidth) {
        return AppSelect(
          label: label,
          showLabel: true,
          options: options,
          value: value,
          onChanged: onChanged,
        );
      }
      final segments = Segmented(
        label: label,
        options: options,
        value: value,
        full: true,
        onChanged: onChanged,
      );
      if (!showLabel) return segments;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s4,
        children: [
          ExcludeSemantics(child: Text(label, style: AppType.label)),
          segments,
        ],
      );
    },
  );
}

/// One of several lines that exclude each other, with room for a button.
class RadioLine extends StatelessWidget {
  const RadioLine({
    super.key,
    required this.label,
    this.description,
    required this.selected,
    this.busy = false,
    this.trailing,
    required this.onPress,
  });
  final String label;
  final String? description;
  final bool selected;

  /// The choice is being saved.
  final bool busy;
  final Widget? trailing;

  /// Null means disabled.
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) => Row(
    spacing: AppSpace.s8,
    children: [
      Expanded(
        child: _Line(
          label: label,
          description: description,
          checked: selected,
          radio: true,
          mark: busy
              ? const Spinner(size: AppIconSize.normal)
              : selected
              ? const _Mark(
                  radius: AppRadius.full,
                  filled: true,
                  child: Icon(
                    AppIcons.check,
                    size: AppIconSize.small,
                    color: AppPalette.onAccent,
                  ),
                )
              : const _Mark(radius: AppRadius.full),
          onPress: onPress,
        ),
      ),
      ?trailing,
    ],
  );
}

/// The checkbox of a folder or group: null means that a part is chosen.
class GroupCheckbox extends StatelessWidget {
  const GroupCheckbox({
    super.key,
    required this.label,
    this.semanticsLabel,
    this.description,
    this.strong = true,
    required this.value,
    required this.onChanged,
  });
  final String label;
  final String? semanticsLabel;
  final String? description;
  final bool strong;
  final bool? value;

  /// Null means disabled.
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => _Line(
    label: label,
    semanticsLabel: semanticsLabel,
    description: description,
    strong: strong,
    checked: value == true,
    mixed: value == null,
    mark: _Mark(
      radius: AppRadius.xs,
      filled: value != false,
      child: value == false
          ? null
          : Icon(
              value == null ? AppIcons.minus : AppIcons.check,
              size: AppIconSize.small,
              color: AppPalette.onAccent,
            ),
    ),
    onPress: onChanged == null ? null : () => onChanged!(value != true),
  );
}

class _Mark extends StatelessWidget {
  const _Mark({required this.radius, this.filled = false, this.child});
  final double radius;
  final bool filled;
  final Widget? child;

  @override
  Widget build(BuildContext context) => Container(
    width: 20,
    height: 20,
    alignment: Alignment.center,
    padding: EdgeInsets.zero,
    decoration: AppDecoration(
      gradient: filled ? AppPalette.accentFill : null,
      border: filled ? null : AppPalette.of(context).controlBorder,
      radius: radius,
    ),
    child: child,
  );
}

class _Line extends StatelessWidget {
  const _Line({
    required this.label,
    this.semanticsLabel,
    this.description,
    this.strong = false,
    required this.checked,
    this.mixed = false,
    this.radio = false,
    required this.mark,
    required this.onPress,
  });
  final String label;
  final String? semanticsLabel;
  final String? description;
  final bool strong, checked, mixed, radio;
  final Widget mark;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    return Pressable(
      label: [
        semanticsLabel ?? label,
        ?description,
        if (mixed) '部分选中',
      ].join('，'),
      button: false,
      bounce: false,
      checked: checked,
      exclusive: radio ? true : null,
      radius: AppRadius.xs,
      onPress: onPress,
      builder: (context, state) {
        final palette = AppPalette.of(context);
        final off = state == PressState.disabled;
        return ConstrainedBox(
          constraints: BoxConstraints(minHeight: density.row),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpace.s4),
            child: Row(
              spacing: AppSpace.s12,
              children: [
                Opacity(opacity: off && !checked ? .5 : 1, child: mark),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: density.labelStyle.copyWith(
                          color: off ? palette.unselected : palette.ink,
                          fontWeight: strong ? FontWeight.w600 : null,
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
        );
      },
    );
  }
}
