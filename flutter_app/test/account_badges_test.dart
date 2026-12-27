import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/features/account/login.dart';
import 'package:keytao/src/ui/theme.dart';

Widget _wrap(Widget child, {UiColorSchemeDto scheme = UiColorSchemeDto.light}) =>
    KeyTaoTheme(
      platform: BridgePlatform.macOs,
      scheme: scheme,
      home: child,
    );

void main() {
  testWidgets('renders level pill, sponsor heart in palette error ink, and admin shield', (
    tester,
  ) async {
    const user = AccountUserDto(
      id: 7,
      name: 'rea',
      level: AccountLevelDto(value: 4, name: '骨干', approvedCount: 125),
      badges: [
        AccountBadgeDto(key: 'sponsor', name: '赞助者'),
        AccountBadgeDto(key: 'admin', name: '管理员'),
        AccountBadgeDto(key: 'unknown', name: '忽略'),
      ],
    );

    expect(AccountBadges.hasAny(user), isTrue);
    expect(AccountBadges.hasIcons(user), isTrue);

    for (final (scheme, brightness) in const [
      (UiColorSchemeDto.light, Brightness.light),
      (UiColorSchemeDto.dark, Brightness.dark),
    ]) {
      await tester.pumpWidget(
        _wrap(const AccountBadges(user: user), scheme: scheme),
      );

      expect(find.text('Lv4 骨干'), findsOneWidget);
      final heart = tester.widget<Icon>(find.byIcon(AppIcons.heartFilled));
      expect(heart.color, AppPalette.resolve(brightness).error);
      expect(heart.semanticLabel, '赞助者');
      final shield = tester.widget<Icon>(find.byIcon(AppIcons.shieldCheck));
      expect(shield.semanticLabel, '管理员');
    }
  });

  testWidgets('hides level pill in compact top-bar mode and handles legacy user', (
    tester,
  ) async {
    const legacy = AccountUserDto(id: 1, name: 'old');
    expect(AccountBadges.hasAny(legacy), isFalse);
    expect(AccountBadges.hasIcons(legacy), isFalse);

    const sponsored = AccountUserDto(
      id: 2,
      name: 'supporter',
      level: AccountLevelDto(value: 2, name: '入门', approvedCount: 5),
      badges: [AccountBadgeDto(key: 'sponsor', name: '赞助者')],
    );

    await tester.pumpWidget(
      _wrap(const AccountBadges(user: sponsored, showLevel: false)),
    );

    expect(find.text('Lv2 入门'), findsNothing);
    expect(find.byIcon(AppIcons.heartFilled), findsOneWidget);
  });
}
