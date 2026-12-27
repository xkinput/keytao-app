import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';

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
                mark,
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
                        Padding(
                          padding: EdgeInsets.only(
                            bottom: radio ? AppSpace.s4 : 0,
                          ),
                          child: Text(
                            text,
                            style: AppType.caption.copyWith(
                              color: palette.muted,
                            ),
                          ),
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
