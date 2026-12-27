import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';

import 'shots.dart';

void main() => shots((s) async {
  await s.open(ShotController(s.platform), page: AppPage.skin);
  await s.shoot('skin');
  await s.shootFull('skin-full');
  await s.tap(find.text('编辑主题'));
  await s.shoot('skin-theme-editor');
});
