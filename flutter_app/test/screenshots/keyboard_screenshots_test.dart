import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';

import 'shots.dart';

void main() => shots((s) async {
  await s.open(ShotController(s.platform), page: AppPage.skin);
  if (s.phone) {
    await s.tap(find.byKey(const ValueKey('filter-sound')));
    await s.shootFull('keyboard-feedback');
  }
  await s.tap(find.byKey(const ValueKey('filter-keyboard')));
  await s.shoot('keyboard');
  await s.shootFull('keyboard-full');
  await s.tap(find.byKey(const ValueKey('keyboard-library-more-button')));
  await s.shoot('keyboard-more');
});
