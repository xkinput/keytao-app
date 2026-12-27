import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/ui/components/components.dart'
    show
        AppButton,
        ButtonRank,
        DialogPane,
        Pressable,
        SectionHeader,
        showAppDialog;
import 'package:keytao/src/ui/components/masonry.dart' show MasonryLayout;
import 'package:keytao/src/ui/features/skin/color_picker.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

Future<void> _pump(WidgetTester tester, Widget child) => tester.pumpWidget(
  KeyTaoTheme(
    platform: BridgePlatform.macOs,
    home: Scaffold(
      body: Align(alignment: Alignment.topLeft, child: child),
    ),
  ),
);

Future<void> _finish(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}

void _setViewport(WidgetTester tester, double width) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 900);
}

void main() {
  test('operation log summaries preserve messages and malformed lines', () {
    expect(parseOperationLog('[14:21:05] [DEPLOY] 部署完成'), (
      time: '14:21',
      message: '部署完成',
    ));
    expect(parseOperationLog('[09:02] [DEPLOY ERROR] Failed [retry]'), (
      time: '09:02',
      message: 'Failed [retry]',
    ));
    for (final line in [
      '[25:21:05] [DEPLOY] bad time',
      '[14:61:05] [DEPLOY ERROR] bad minute',
      '[14:21:99] [DEPLOY] bad second',
      '[DEPLOY ERROR] missing timestamp',
      '[14:21:05] [DEPLOY]',
      'raw message',
    ]) {
      expect(parseOperationLog(line), (time: null, message: line));
    }
  });

  testWidgets('section labels are headings', (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, const SectionHeader(title: '外观'));
    expect(
      tester.getSemantics(find.text('外观')).flagsCollection.isHeader,
      isTrue,
    );
    semantics.dispose();
  });

  testWidgets('accent swatches wrap at a fixed width and gap', (tester) async {
    final controller = ViewController(BridgePlatform.macOs);
    addTearDown(controller.dispose);
    for (final layout in [
      (width: 500.0, rows: [11]),
      (width: 300.0, rows: [8, 3]),
      (width: 180.0, rows: [5, 5, 1]),
    ]) {
      await _pump(
        tester,
        SizedBox(
          width: layout.width,
          child: AccentPicker(controller: controller),
        ),
      );
      final rows = <double, List<double>>{};
      for (final element
          in find
              .ancestor(
                of: find.byType(ThemeColorSwatch),
                matching: find.byType(Pressable),
              )
              .evaluate()) {
        final box = tester.getRect(
          find.byElementPredicate((e) => e == element),
        );
        expect(box.size, const Size.square(32));
        (rows[box.top] ??= []).add(box.left);
      }
      expect(rows.values.map((row) => row.length), layout.rows);
      for (final row in rows.values) {
        for (var i = 1; i < row.length; i++) {
          expect(row[i] - row[i - 1], 32);
        }
      }
      expect(tester.takeException(), isNull);
    }
    await _finish(tester);
  });

  testWidgets('masonry layouts stack cells below the shorter column', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    _setViewport(tester, 1000);
    await _pump(
      tester,
      const SizedBox(
        width: 640,
        child: MasonryLayout(
          columns: 2,
          children: [
            SizedBox(key: ValueKey('cell-0'), height: 40),
            SizedBox(key: ValueKey('cell-1'), height: 200),
            SizedBox(key: ValueKey('cell-2'), height: 40),
          ],
        ),
      ),
    );
    final first = tester.getRect(find.byKey(const ValueKey('cell-0')));
    final second = tester.getRect(find.byKey(const ValueKey('cell-1')));
    final third = tester.getRect(find.byKey(const ValueKey('cell-2')));
    expect(third.top, lessThan(second.bottom));
    expect(third.left, first.left);
    await _finish(tester);
  });

  testWidgets('masonry layouts align near-equal cells to a shared row top', (
    tester,
  ) async {
    await _pump(
      tester,
      SizedBox(
        width: 640,
        child: MasonryLayout(
          columns: 2,
          children: [
            for (var i = 0; i < 4; i++)
              SizedBox(
                key: ValueKey('cell-$i'),
                height: const [40.0, 39.5, 40.0, 40.0][i],
              ),
          ],
        ),
      ),
    );
    final cells = [
      for (var i = 0; i < 4; i++) tester.getRect(find.byKey(ValueKey('cell-$i'))),
    ];
    expect(cells[1].height, 39.5);
    expect(cells[2].top, 40);
    expect(cells[3].top, 40);
    expect(cells[2].left, cells[0].left);
    expect(cells[3].left, cells[1].left);
    await _finish(tester);
  });

  testWidgets('masonry layouts align the last row hairlines', (tester) async {
    await _pump(
      tester,
      Builder(
        builder: (context) => SizedBox(
          width: 640,
          child: MasonryLayout(
            columns: 2,
            border: BorderSide(color: AppPalette.of(context).hairline),
            children: const [
              SizedBox(key: ValueKey('cell-0'), height: 100),
              SizedBox(key: ValueKey('cell-1'), height: 112),
            ],
          ),
        ),
      ),
    );
    expect(
      tester.renderObject(find.byType(MasonryLayout)),
      paints
        ..line(p1: const Offset(320, 0), p2: const Offset(320, 112))
        ..line(p1: const Offset(320, 112), p2: const Offset(640, 112))
        ..line(p1: const Offset(0, 112), p2: const Offset(320, 112)),
    );
    expect(tester.getSize(find.byKey(const ValueKey('cell-0'))).height, 100);
    await _finish(tester);
  });

  testWidgets('dialogs drop a local palette and keep action callbacks', (
    tester,
  ) async {
    final page = AppPalette.resolve(Brightness.light);
    AppPalette? dialogPalette;
    Future<bool?>? result;
    var confirmations = 0;
    await _pump(
      tester,
      PaletteScope(
        palette: page.onTint,
        child: Builder(
          builder: (context) => AppButton(
            'Open',
            onPress: () {
              result = showAppDialog<bool>(
                context,
                builder: (context) {
                  dialogPalette = AppPalette.of(context);
                  return DialogPane(
                    title: 'Dialog',
                    actions: [
                      AppButton(
                        'Confirm',
                        onPress: () {
                          confirmations++;
                          Navigator.of(context).pop(true);
                        },
                      ),
                    ],
                    child: const Text('Content'),
                  );
                },
              );
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    // The one of every dialog, not the tinted one around the button.
    expect(dialogPalette, same(page.onGlass));
    expect(dialogPalette, isNot(same(page.onTint)));
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(confirmations, 1);
    expect(await result, isTrue);
    expect(find.text('Confirm'), findsNothing);
    await _finish(tester);
  });

  for (final brightness in Brightness.values) {
    testWidgets('palette follows $brightness with the brand accent', (
      tester,
    ) async {
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      final probe = GlobalKey();
      final home = Center(
        key: probe,
        child: AppButton(
          '使用中',
          rank: ButtonRank.primary,
          icon: AppIcons.check,
          onPress: () {},
        ),
      );
      await tester.pumpWidget(
        KeyTaoTheme(platform: BridgePlatform.macOs, home: home),
      );
      await tester.pumpAndSettle();
      final context = probe.currentContext!;
      final palette = AppPalette.of(context);
      expect(palette, same(AppPalette.resolve(brightness)));
      expect(Theme.of(context).scaffoldBackgroundColor, palette.ground);
      expect(Theme.of(context).colorScheme.surface, palette.surface);
      expect(context.theme.colors.brightness, brightness);
      expect(context.theme.colors.background, palette.ground);
      expect(context.theme.colors.card, palette.surface);
      final label = tester.widget<Text>(find.text('使用中'));
      expect(
        label.style?.color,
        ChromeAccent.foreground(AppPalette.accent),
      );
      await _finish(tester);
    });
  }
}
