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
    required Widget this.below,
  }) : icon = null,
       leading = null,
       value = null,
       control = null,
       onPress = null,
       chevron = false,
       endIcon = null,
       danger = false,
       enabled = true;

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
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final density = AppDensity.of(context);
    if (below case final below?) {
      return Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: AppSpace.s8,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s8,
          children: [if (label != null) _text(context, off: false), below],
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
          Text(text, style: AppType.caption.copyWith(color: palette.muted)),
      ],
    );
  }

  Widget _line(BuildContext context, AppDensity density, {required bool off}) {
    final palette = AppPalette.of(context);
    final tall = description != null;
    final end = value != null || control != null || chevron;
    final trailing = [
      if (value case final text?)
        Flexible(
          child: Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: density.labelStyle.copyWith(color: palette.muted),
          ),
        ),
      if (control case final control?)
        value == null ? Flexible(child: control) : control,
      if (chevron)
        Icon(
          endIcon ?? AppIcons.chevronRight,
          size: AppIconSize.small,
          color: palette.muted,
        ),
    ];
    return ConstrainedBox(
      constraints: BoxConstraints(
        minHeight: tall ? density.rowTall : density.row,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpace.s16,
          vertical: !tall
              ? AppSpace.s4
              : density.isTouch && !end
              ? AppSpace.s12
              : AppSpace.s8,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            spacing: AppSpace.s12,
            children: [
              if (icon case final icon?)
                Icon(
                  icon,
                  size: AppIconSize.normal,
                  color: danger && !off ? palette.error : palette.muted,
                ),
              ?leading,
              Expanded(child: _text(context, off: off)),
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
