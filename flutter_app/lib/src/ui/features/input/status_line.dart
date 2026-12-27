import 'package:material_ui/material_ui.dart';

import '../../app_icons.dart';
import '../../components/components.dart';

/// One line of a running or finished job: a small symbol with its text. The
/// text can be selected, so that a message can be copied.
class StatusLine extends StatelessWidget {
  const StatusLine(
    this.text, {
    super.key,
    this.tone = Tone.neutral,
    this.icon,
    this.iconSize = AppIconSize.small,
    this.busy = false,
    this.style = AppType.body,
    this.textColor,
  });

  /// Something went wrong here.
  const StatusLine.error(
    this.text, {
    super.key,
    this.style = AppType.body,
    this.iconSize = AppIconSize.small,
    this.textColor,
  }) : tone = Tone.error,
       icon = AppIcons.alertCircle,
       busy = false;

  final String text;
  final Tone tone;
  final IconData? icon;
  final double iconSize;
  final bool busy;
  final TextStyle style;
  final Color? textColor;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final ink =
        textColor ??
        switch (tone) {
          Tone.error => palette.error,
          Tone.warning => palette.warningText,
          _ => palette.ink,
        };
    final symbol = switch (tone) {
      Tone.error => palette.error,
      Tone.warning => palette.warning,
      Tone.success => palette.success,
      _ => busy ? palette.ink : palette.muted,
    };
    final line = MediaQuery.textScalerOf(context).scale(
      style.fontSize! * style.height!,
    );
    return Semantics(
      container: true,
      liveRegion: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: AppSpace.s8,
        children: [
          if (busy || icon != null)
            SizedBox(
              height: line > iconSize ? line : iconSize,
              child: Center(
                widthFactor: 1,
                child: busy
                    ? Spinner(size: iconSize, color: symbol)
                    : Icon(icon, size: iconSize, color: symbol),
              ),
            ),
          Expanded(
            child: SelectionArea(
              child: Text(text, style: style.copyWith(color: ink)),
            ),
          ),
        ],
      ),
    );
  }
}
