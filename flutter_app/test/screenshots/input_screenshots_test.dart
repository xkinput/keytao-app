import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shots.dart';

void main() => shots((s) async {
  await s.open(ShotController(s.platform));
  await s.shoot('input');
  await s.shootFull('input-full');
  await s.tap(find.byKey(const ValueKey('add-scheme-button')));
  await s.shoot('input-add-scheme');
});
