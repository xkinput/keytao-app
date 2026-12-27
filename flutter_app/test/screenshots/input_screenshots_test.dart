import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';

import 'shots.dart';

void main() => shots((s) async {
  // The old try-out card keeps its height when the font of its preview arrives,
  // until something else moves. Goes away with the card.
  Future<void> open(ShotController c) async {
    await s.open(c);
    s.tester.takeException();
    s.tester.view.physicalSize = s.size + const Offset(1, 0);
    await s.settle();
    s.tester.view.physicalSize = s.size;
    await s.settle();
  }

  await open(ShotController(s.platform));
  await s.shoot('input');
  await s.shootFull('input-full');
  await s.tap(find.byKey(const ValueKey('add-scheme-button')));
  await s.shoot('input-add-scheme');

  await open(
    ShotController(s.platform)
      ..userWordsReportScheme = 'keytao'
      ..userWordsReport = const UserWordsReportDto(
        removed: [],
        conflicts: [ShotController.conflict],
      ),
  );
  await s.tap(find.text('查看冲突'));
  await s.shoot('input-conflicts');
});
