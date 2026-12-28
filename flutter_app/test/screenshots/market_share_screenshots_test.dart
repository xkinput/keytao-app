import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/ui/features/market/market_mine_page.dart';
import 'package:keytao/src/ui/features/market/market_share_page.dart';
import 'package:keytao/src/ui/shell_frame.dart';

import '../market_share_fixture.dart';
import 'shots.dart';

void main() {
  group('market-share', () {
    late MarketShareCore core;
    shots((s) async {
      final c = MarketShareController(s.platform, core);
      c.activePage = AppPage.skin;
      core.addOwnKeyboard(c);

      await s.open(
        c,
        page: AppPage.skin,
        home: ShellFrame(
          controller: c,
          child: MarketSharePage(controller: c),
        ),
      );
      await s.shootFull('market-share');

      // Select theme with own picture to capture market-share-own-picture.
      await s.tap(find.byKey(const ValueKey('market-pick-theme-my.mist')));
      await s.shootFull('market-share-own-picture');
    }, core: () => core = MarketShareCore());
  });

  group('market-mine', () {
    late MarketShareCore core;
    shots((s) async {
      final c = MarketShareController(s.platform, core);
      c.activePage = AppPage.skin;
      core.seedPrototypeMine(c);

      await s.open(
        c,
        page: AppPage.skin,
        home: ShellFrame(
          controller: c,
          child: MarketMinePage(controller: c),
        ),
      );
      await s.shootFull('market-mine');
    }, core: () => core = MarketShareCore());
  });
}
