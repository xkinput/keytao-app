import 'package:material_ui/material_ui.dart';

import '../app_icons.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'controls.dart';
import 'surface.dart';

/// A titled card with [SettingTile]s, parted by inset lines.
class SettingGroup extends StatelessWidget {
  const SettingGroup({
    super.key,
    this.title,
    this.description,
    this.trailing = const [],
    required this.children,
  });

  final String? title;
  final String? description;
  final List<Widget> trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s8,
      children: [
        if (title case final title?)
          SectionHeader(
            title: title,
            description: description,
            trailing: trailing,
          ),
        Container(
          decoration: AppDecoration(
            color: palette.surfaceFill,
            border: palette.line,
            highlight: palette.highlight,
            radius: AppRadius.lg,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(
              AppRadius.lg - AppDecoration.borderWidth,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (index, child) in children.indexed)
                  index == 0
                      ? child
                      : Stack(
                          children: [
                            child,
                            Positioned(
                              left: AppSpace.s16,
                              right: AppSpace.s16,
                              top: 0,
                              height: 1,
                              child: ColoredBox(color: palette.line),
                            ),
                          ],
                        ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// One line of a [SettingGroup]: a label with a [control], or a line to
/// press.
class SettingTile extends StatelessWidget {
  /// A label with a control, a value or both.
  const SettingTile({
    super.key,
    required String this.label,
    this.description,
    this.icon,
    this.leading,
    this.value,
    this.control,
    this.enabled = true,
  }) : onPress = null,
       chevron = false,
       endIcon = null,
       danger = false,
       expanded = null,
       below = null;

  /// A line that opens something or starts it.
  const SettingTile.action({
    super.key,
    required String this.label,
    this.description,
    this.icon,
    this.leading,
    this.value,
    this.chevron = true,
    this.endIcon,
    this.danger = false,
    this.expanded,
    required this.onPress,
  }) : control = null,
       enabled = true,
       below = null;

  /// A control that needs the whole width, below its label. An `AppSlider`
  /// and a field bring their own: leave [label] out.
  const SettingTile.stacked({
    super.key,
    this.label,
    this.description,
    this.enabled = true,
    required Widget this.below,
  }) : icon = null,
       leading = null,
       value = null,
       control = null,
       onPress = null,
       chevron = false,
       endIcon = null,
       danger = false,
       expanded = null;

  final String? label;
  final String? description;
  final IconData? icon;
  final Widget? leading;
  final String? value;
  final Widget? control;
  final Widget? below;

  /// Off for a line that only opens a dialog.
  final bool chevron;

  /// In place of the chevron, for a line that leaves the App.
  final IconData? endIcon;
  final bool danger;
  final bool enabled;

  /// Set for a line that shows more lines below it.
  final bool? expanded;
  final VoidCallback? onPress;

  /// Whether a [Segmented] with [names] has room next to [label] in a tile that
  /// is [width] wide, with [beside] for a button between the two.
  static bool hasRoom(
    BuildContext context,
    double width,
    String label,
    Iterable<String> names, {
    double beside = 0,
  }) {
    final control = Segmented.widthOf(context, names) + beside;
    final text = MediaQuery.textScalerOf(context)
        .scale(AppDensity.of(context).labelStyle.fontSize! * label.length);
    final room = width - 2 * AppSpace.s16;
    return control <= room * .7 && control + AppSpace.s12 + text <= room;
  }

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    if (below case final below?) {
      final slop = touchSlop(context).top;
      final vertical = description != null && density.isTouch
          ? AppSpace.s12
          : AppSpace.s8;
      return Padding(
        // The touch area of the control reaches into the space around it. A
        // slider has all of it below.
        padding: EdgeInsets.fromLTRB(
          AppSpace.s16,
          vertical,
          AppSpace.s16,
          vertical - (label == null ? 2 * slop : slop),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8 - slop,
          children: [
            if (label != null) _text(context, off: !enabled),
            below,
          ],
        ),
      );
    }
    if (control != null || onPress == null && !chevron && !danger) {
      return _line(context, density, off: !enabled);
    }
    return Pressable(
      label: [label!, ?description, ?value].join('，'),
      radius: AppRadius.lg,
      ringInside: true,
      bounce: false,
      expanded: expanded,
      onPress: onPress,
      builder: (context, state) {
        final palette = AppPalette.of(context);
        return ColoredBox(
          color: switch (state) {
            PressState.hovered => palette.hover,
            PressState.pressed => palette.control,
            _ => const Color(0x00000000),
          },
          child: _line(context, density, off: state == PressState.disabled),
        );
      },
    );
  }

  Widget _text(BuildContext context, {required bool off}) {
    final palette = AppPalette.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label!,
          style: AppDensity.of(context).labelStyle.copyWith(
            color: off
                ? palette.unselected
                : danger
                ? palette.error
                : palette.ink,
          ),
        ),
        if (description case final text?)
          Text(
            text,
            style: AppType.caption.copyWith(color: palette.mutedControl),
          ),
      ],
    );
  }

  Widget _line(BuildContext context, AppDensity density, {required bool off}) {
    final palette = AppPalette.of(context);
    final tall = description != null;
    final end = value != null || control != null || chevron;
    // The touch area of the control reaches into the space around it. A switch
    // is 48 high by design.
    final slop = control == null || control is AppSwitch
        ? 0.0
        : touchSlop(context).top;
    final trailing = [
      if (value case final text?)
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: density.labelStyle.copyWith(color: palette.mutedControl),
          ),
        ),
      if (control case final control?)
        value == null ? Flexible(child: control) : control,
      if (chevron)
        Icon(
          endIcon ?? AppIcons.chevronRight,
          size: AppIconSize.small,
          color: palette.mutedControl,
        ),
    ];
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: tall ? density.rowTall : density.row,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical:
              (!tall
                  ? AppSpace.s4
                  : density.isTouch && !end
                  ? AppSpace.s12
                  : AppSpace.s8) -
              slop,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            spacing: AppSpace.s12,
            children: [
              if (icon case final icon?)
                Icon(
                  icon,
                  size: AppIconSize.normal,
                  color: danger && !off ? palette.error : palette.mutedControl,
                ),
              ?leading,
              Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(vertical: slop),
                  child: _text(context, off: off),
                ),
              ),
              if (trailing.isNotEmpty)
                ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: constraints.maxWidth * .7,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: AppSpace.s8,
                    children: trailing,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A label with a [Segmented]: beside it, or below it where the two do not fit
/// on one line.
class SegmentedTile<T extends Object> extends StatelessWidget {
  const SegmentedTile({
    super.key,
    required this.label,
    this.description,
    required this.options,
    required this.value,
    this.disabled = const {},
    required this.onChanged,
  });
  final String label;
  final String? description;
  final Map<T, String> options;
  final T? value;

  /// Options that cannot be chosen now.
  final Set<T> disabled;

  /// Null means disabled.
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final touch = AppDensity.of(context).isTouch;
      final beside =
          SettingTile.hasRoom(context, box.maxWidth, label, options.values) &&
          (description == null || !touch);
      final segmented = Segmented<T>(
        label: label,
        full: !beside,
        options: options,
        value: value,
        disabled: disabled,
        onChanged: onChanged,
      );
      return beside
          ? SettingTile(
              label: label,
              description: description,
              enabled: onChanged != null,
              // Keeps the tray off the lines of its row.
              control: Padding(
                padding: EdgeInsets.symmetric(
                  vertical: touch ? AppSpace.s4 : 0,
                ),
                child: segmented,
              ),
            )
          : SettingTile.stacked(
              label: label,
              description: description,
              enabled: onChanged != null,
              below: segmented,
            );
    },
  );
}
