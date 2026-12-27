import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';

import 'shots.dart';

void main() => shots((s) async {
  await s.open(ShotController(s.platform), page: AppPage.library);
  await s.shoot('library');
  await s.shootFull('library-full');
  await s.tap(find.text('查看自造词'));
  await s.shoot('library-words');
  await s.open(ShotController(s.platform)..signIn(), page: AppPage.library);
  await s.shootFull('library-signed-in');
});
