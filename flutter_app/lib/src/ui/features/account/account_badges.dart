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

  static const sponsorHeartColor = Color(0xFFF472B6);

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
                  ? sponsorHeartColor
                  : AppPalette.of(context).muted,
              semanticLabel: badge.name,
            ),
          ),
      ],
    );
  }
}

/// The two stars that stand for the AI.
class AiSparkleIcon extends StatelessWidget {
  const AiSparkleIcon({super.key, this.size = 14, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final resolved =
        color ?? IconTheme.of(context).color ?? AppPalette.of(context).ink;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _AiSparklePainter(resolved)),
    );
  }
}

class _AiSparklePainter extends CustomPainter {
  const _AiSparklePainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    void drawStar(Offset center, double radius) {
      final path = Path()
        ..moveTo(center.dx, center.dy - radius)
        ..quadraticBezierTo(center.dx, center.dy, center.dx + radius, center.dy)
        ..quadraticBezierTo(center.dx, center.dy, center.dx, center.dy + radius)
        ..quadraticBezierTo(center.dx, center.dy, center.dx - radius, center.dy)
        ..quadraticBezierTo(center.dx, center.dy, center.dx, center.dy - radius)
        ..close();
      canvas.drawPath(path, paint);
    }

    drawStar(Offset(size.width * 0.42, size.height * 0.56), size.width * 0.40);
    drawStar(Offset(size.width * 0.78, size.height * 0.24), size.width * 0.20);
  }

  @override
  bool shouldRepaint(_AiSparklePainter oldDelegate) =>
      oldDelegate.color != color;
}
