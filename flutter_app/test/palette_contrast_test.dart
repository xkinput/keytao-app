import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/ui/components/surface.dart';
import 'package:keytao/src/ui/theme/palette.dart';

double _contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (math.max(x, y) + .05) / (math.min(x, y) + .05);
}

/// Every colour of a painted box, right of and below [from].
Future<List<Color>> _pixels(
  Size size,
  void Function(Canvas, Rect) draw, {
  Offset from = Offset.zero,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)..translate(-from.dx, -from.dy);
  draw(canvas, Offset.zero & size);
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (size.width - from.dx).ceil(),
    (size.height - from.dy).ceil(),
  );
  final bytes = (await image.toByteData())!;
  final seen = <int>{
    for (var at = 0; at < bytes.lengthInBytes; at += 4) bytes.getUint32(at),
  };
  image.dispose();
  picture.dispose();
  return [
    for (final rgba in seen)
      Color.fromARGB(255, rgba >> 24, rgba >> 16 & 255, rgba >> 8 & 255),
  ];
}

List<Color> _over(List<Color> under, Color fill) => [
  for (final color in under) Color.alphaBlend(fill, color),
];

List<Color> _gradient(List<Color> under, (Color, Color) stops) => [
  for (var i = 0; i <= 8; i++)
    ..._over(under, Color.lerp(stops.$1, stops.$2, i / 8)!),
];

/// Colours of the prototype that the owner approved ("the App must look exactly
/// like it") and that stay below the limits of WCAG. They may not get weaker.
const _asInPrototype = {
  'outline on hero': 2.31,
  'outline on selected card': 2.33,
  'segment on chrome': 3.99,
  'segment on menu': 4.18,
  'segment on hero': 2.99,
  'segment on selected card': 3.0,
  'segment on info banner': 3.88,
  'segment on warning banner': 4.26,
  'segment on error banner': 4.45,
  'chosen segment on chrome': 4.25,
  'chosen segment on menu': 4.39,
  'chosen segment on hero': 3.99,
  'chosen segment on selected card': 3.99,
  'error text on hero': 3.77,
  'star': 2.63,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final brightness in Brightness.values) {
    for (final glass in [true, false]) {
      test('text and outlines, ${brightness.name}, '
          '${glass ? 'glass' : 'solid'}', () async {
        final page = AppPalette.resolve(brightness, glass: glass);
        final chrome = page.onGlass, tint = page.onTint;

        // The ground with its glows, where a page can put content: inside its
        // margin and below the header.
        final ground = [
          for (final (size, from) in const [
            (Size(390, 844), Offset(16, 56)),
            (Size(1200, 820), Offset(224, 72)),
          ])
            ...await _pixels(size, (canvas, rect) {
              canvas.drawRect(rect, Paint()..color = page.ground);
              paintGlows(canvas, rect, page.ambientGlows);
            }, from: from),
        ];
        final bar = [
          for (final size in const [Size(390, 56), Size(1200, 72)])
            ...await _pixels(size, (canvas, rect) {
              // The top of the window that [size] belongs to.
              final window =
                  Offset.zero & Size(size.width, size.width < 600 ? 844 : 820);
              canvas.drawRect(window, Paint()..color = page.ground);
              paintGlows(canvas, window, page.ambientGlows);
            }),
        ];
        final hero = [
          for (final size in const [Size(358, 190), Size(536, 178)])
            ...await _pixels(
              size,
              (canvas, rect) =>
                  AppDecoration(
                      color: page.heroGround,
                      glows: page.heroGlows,
                    ).createBoxPainter()
                    ..paint(canvas, Offset.zero, ImageConfiguration(size: size))
                    ..dispose(),
            ),
        ];
        // The brightest and the darkest pixel decide for a flat colour above.
        List<Color> ends(List<Color> all) {
          all.sort(
            (a, b) => a.computeLuminance().compareTo(b.computeLuminance()),
          );
          return [all.first, all.last];
        }

        final base = ends(ground);
        final mesh = ends(hero);
        final card = _over(base, page.surfaceFill);
        final stage = _over(base, page.stageFill);
        final info = _over(base, page.infoFill);
        final selected = _gradient(card, page.softFill);

        // Anything can lie behind glass, input themes in black and white too.
        final behind = glass
            ? [
                ...base,
                ...card,
                ...mesh,
                AppPalette.accentFill.$1,
                AppPalette.accentFill.$2,
                const Color(0xFF000000),
                const Color(0xFFFFFFFF),
              ]
            : base;
        final header = _over(behind, page.chromeFill);
        final floating = _over(behind, page.floatFill);
        final dialog = _over(_over(behind, page.scrim), page.floatFill);

        final failures = <String>[];
        void check(String name, Color ink, List<Color> on, [double min = 4.5]) {
          final worst = on
              .map((color) => _contrast(ink, color))
              .reduce(math.min);
          if (worst < (_asInPrototype[name] ?? min)) {
            failures.add('$name ${worst.toStringAsFixed(2)}');
          }
        }

        for (final (name, on, look) in [
          ('ground', base, page),
          ('card', card, page),
          ('stage', stage, chrome),
          ('chrome', header, chrome),
          ('menu', floating, chrome),
          ('dialog', dialog, chrome),
          ('hero', mesh, tint),
          ('selected card', selected, tint),
          ('info banner', info, tint),
          ('warning banner', [page.warningSoft], tint),
          ('error banner', [page.errorSoft], tint),
        ]) {
          final fill = look.tinted ? look.tint : look.control;
          final button = [
            ..._over(on, fill),
            if (!look.tinted) ...[
              ..._over(on, look.controlHover),
              ..._over(on, look.controlPress),
            ] else ...[
              ..._over(_over(on, fill), look.hover),
              ..._over(_over(on, fill), look.control),
            ],
          ];
          check('ink on $name', look.ink, on);
          check('muted on $name', look.muted, on);
          check('focus ring on $name', look.focus, on, 3);
          // Fields and switches: not in a bar, not in a menu.
          if (!const ['stage', 'chrome', 'menu'].contains(name)) {
            check('outline on $name', look.controlBorder, on, 3);
          }
          check('button on $name', look.ink, [
            ...button,
            ..._over(on, look.hover),
          ]);
          check('segment on $name', look.mutedControl, _over(on, fill));
          check(
            'chosen segment on $name',
            look.ink,
            _over(_over(on, fill), look.thumbFill),
          );
          check('chip, tile, badge on $name', look.onAccentSoft, [
            if (look.tinted)
              ..._over(on, fill)
            else
              ..._gradient(on, look.softFill),
          ]);
          if (look.tinted) continue;
          check('field on $name', look.ink, _over(on, look.fieldFill));
          check(
            'placeholder on $name',
            look.mutedControl,
            _over(on, look.fieldFill),
          );
        }

        check('accent icon', page.accentUi, [
          ...base,
          ...card,
          ...info,
          ...floating,
        ], 3);
        for (final (name, on) in [
          ('hero', mesh),
          ('selected card', selected),
          ('info banner', info),
        ]) {
          check('error text on $name', tint.error, on);
          check('success dot on $name', tint.success, on, 3);
          check('danger button on $name', tint.error, [tint.errorSoft]);
        }
        check('danger button', page.error, [
          page.errorSoft,
          page.errorSoftHover,
        ]);
        check('mutedSecondary on card', page.mutedSecondary, card);
        check('accentText', page.accentText, [...base, ...card]);
        check('error text', page.error, [...base, ...card, ...floating]);
        check('warning text', page.warningText, [page.warningSoft, ...card]);
        check('success badge', page.successForeground, [
          page.successBackground,
        ]);
        check('success dot', page.success, [...card, ...mesh], 3);
        check('warning icon', page.warning, [page.warningSoft, ...card], 3);
        check('error icon', page.error, [page.errorSoft], 3);
        // Both sit in the page header, alone and on a grey button.
        final top = ends(bar);
        check('star', page.star, [
          ...top,
          ..._over(top, page.control),
          ...header,
          ..._over(header, page.control),
        ], 3);
        check('title', page.ink, top);
        for (final fill in [
          AppPalette.accentFill,
          AppPalette.accentFillHover,
          AppPalette.accentFillPress,
        ]) {
          check(
            'text on accent',
            AppPalette.onAccent,
            _gradient([page.ground], fill),
          );
        }

        expect(failures, isEmpty);
      });
    }
  }
}
