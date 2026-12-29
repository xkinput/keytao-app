import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/ui/theme_ink_text.dart';

/// The two fonts draw the same normal letters, but their tables claim nearly
/// all of the line above (`high`) or below (`low`) the baseline.
void main() {
  const box = 30.0;

  for (final name in ['high', 'low']) {
    testWidgets('text stays whole and centered with the $name font', (
      tester,
    ) async {
      final style = TextStyle(
        fontFamily: 'ThemeFont-$name',
        fontSize: 20,
        color: const Color(0xFFFFFFFF),
      );
      await tester.runAsync(() async {
        final bytes = await File(
          'test/fixtures/fonts/theme-font-$name.ttf',
        ).readAsBytes();
        await (FontLoader(
          style.fontFamily!,
        )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
        await ThemeFontInkCache.instance.prewarm(style);
      });

      Future<(int, int)> inkRows(String text) async {
        final key = GlobalKey();
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: RepaintBoundary(
                key: key,
                child: SizedBox(
                  width: 160,
                  height: box * 3,
                  child: Center(
                    child: SizedBox(
                      height: box,
                      child: ThemeInkText(text, style: style, maxHeight: box),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final data = await tester.runAsync(() async {
          final image = await boundary.toImage();
          final data = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          image.dispose();
          return data!;
        });
        final rows = [
          for (var y = 0; y < box * 3; y++)
            if ([
              for (var x = 0; x < 160; x++)
                data!.getUint8((y * 160 + x) * 4 + 3),
            ].any((alpha) => alpha > 40))
              y - box.toInt(),
        ];
        return (rows.first, rows.last + 1);
      }

      final (top, bottom) = await inkRows('国AgypÉ');
      expect(top, greaterThanOrEqualTo(0));
      expect(bottom, lessThanOrEqualTo(box));
      final (refTop, refBottom) = await inkRows('国');
      expect((refTop + refBottom) / 2, closeTo(box / 2, 1.5));
    });
  }
}
