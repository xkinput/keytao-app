import 'package:material_ui/material_ui.dart';

import '../../components/components.dart';

/// A button with a text that opens a menu.
class MenuButton extends StatelessWidget {
  const MenuButton(
    this.label, {
    super.key,
    this.semanticsLabel,
    this.rank = ButtonRank.secondary,
    this.icon,
    this.iconEnd,
    this.enabled = true,
    required this.groups,
  });
  final String label;
  final String? semanticsLabel;
  final ButtonRank rank;
  final IconData? icon;
  final IconData? iconEnd;
  final bool enabled;
  final List<List<MenuEntry>> groups;

  @override
  Widget build(BuildContext context) => AppMenu(
    groups: groups,
    trigger: (context, {required open, required toggle, required focusNode}) =>
        // An AppButton has a focus node of its own. The menu needs this one to
        // measure its trigger.
        Focus(
          focusNode: focusNode,
          canRequestFocus: false,
          child: Semantics(
            expanded: open,
            child: AppButton(
              label,
              semanticsLabel: semanticsLabel,
              rank: rank,
              icon: icon,
              iconEnd: iconEnd,
              onPress: enabled ? toggle : null,
            ),
          ),
        ),
  );
}
