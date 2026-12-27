import 'package:forui/forui.dart' show FTooltip;
import 'package:material_ui/material_ui.dart';

import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';

/// Level, sponsor and administrator marks after the name of an account.
class AccountBadges extends StatelessWidget {
  const AccountBadges({
    super.key,
    required this.user,
    this.showLevel = true,
    this.iconSize = 15,
  });

  static Color sponsorHeartColorOf(BuildContext context) =>
      AppPalette.of(context).error;

  final AccountUserDto user;
  final bool showLevel;
  final double iconSize;

  static bool isKnownBadge(AccountBadgeDto badge) =>
      badge.key == 'sponsor' || badge.key == 'admin';

  static bool hasIcons(AccountUserDto user) => user.badges.any(isKnownBadge);

  static bool hasAny(AccountUserDto user) =>
      user.level != null || hasIcons(user);

  @override
  Widget build(BuildContext context) {
    final level = showLevel ? user.level : null;
    final icons = user.badges.where(isKnownBadge).toList(growable: false);
    if (level == null && icons.isEmpty) return const SizedBox.shrink();

    return Wrap(
      spacing: AppSpace.s8,
      runSpacing: AppSpace.s4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (level != null) StatusBadge('Lv${level.value} ${level.name}'),
        for (final badge in icons)
          FTooltip(
            tipBuilder: (_, _) => Text(badge.name),
            child: Icon(
              badge.key == 'sponsor'
                  ? AppIcons.heartFilled
                  : AppIcons.shieldCheck,
              size: iconSize,
              color: badge.key == 'sponsor'
                  ? sponsorHeartColorOf(context)
                  : AppPalette.of(context).muted,
              semanticLabel: badge.name,
            ),
          ),
      ],
    );
  }
}
