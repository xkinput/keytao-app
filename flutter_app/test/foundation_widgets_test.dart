import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/ui/components/components.dart' show Pressable;
import 'package:keytao/src/ui/features/skin/color_picker.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/settings.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/widgets.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

final _tappables = find.byWidgetPredicate((widget) => widget is FTappable);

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
    await _pump(tester, const EyebrowLabel('外观'));
    expect(tester.getSemantics(find.text('外观')).headingLevel, 2);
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

  testWidgets('text radios expose exclusive checked and disabled semantics', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final changes = <int>[];
      await _pump(
        tester,
        BigTextRadioGroup<int>(
          label: '候选模式',
          value: 0,
          options: const {0: '横排', 1: '竖排', 2: '隐藏'},
          disabled: const {1},
          onChanged: changes.add,
        ),
      );
      expect(
        tester.getSemantics(find.byType(RadioGroup<int>)),
        isSemantics(role: SemanticsRole.radioGroup),
      );
      for (final label in ['横排', '竖排', '隐藏']) {
        expect(
          tester.getSemantics(find.bySemanticsLabel(label)),
          isSemantics(
            label: label,
            hasCheckedState: true,
            isChecked: label == '横排',
            isInMutuallyExclusiveGroup: true,
            isEnabled: label != '竖排',
            isButton: false,
          ),
        );
      }
      await tester.tap(find.text('竖排'));
      await tester.tap(find.text('横排'));
      expect(changes, isEmpty);
      await tester.tap(find.text('隐藏'));
      expect(changes, [2]);
    } finally {
      await _finish(tester);
      semantics.dispose();
    }
  });

  testWidgets('text radios support arrow wrapping and Space selection', (
    tester,
  ) async {
    var value = 0;
    final changes = <int>[];
    await _pump(
      tester,
      StatefulBuilder(
        builder: (context, setState) => BigTextRadioGroup<int>(
          label: '候选模式',
          value: value,
          options: const {0: '横排', 1: '竖排', 2: '隐藏'},
          disabled: const {1},
          onChanged: (selected) => setState(() {
            value = selected;
            changes.add(selected);
          }),
        ),
      ),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(value, 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(value, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(value, 2);

    final firstRadio = tester.widget<FTappable>(
      find.ancestor(of: find.text('横排'), matching: _tappables),
    );
    firstRadio.focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(value, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(changes, [2, 0, 2, 0]);
    await _finish(tester);
  });

  testWidgets('text radios retain nullable options and disabled groups', (
    tester,
  ) async {
    final changes = <String?>[];
    await _pump(
      tester,
      BigTextRadioGroup<String?>(
        label: '配色',
        value: 'day',
        options: const {null: '自动', 'day': '白天'},
        onChanged: changes.add,
      ),
    );
    await tester.tap(find.text('自动'));
    expect(changes, [null]);

    await _pump(
      tester,
      const BigTextRadioGroup<String?>(
        label: '配色',
        value: 'day',
        options: {null: '自动', 'day': '白天'},
      ),
    );
    await tester.tap(find.text('自动'));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(changes, [null]);
    await _finish(tester);
  });

  testWidgets('text radio type size changes at the 720 layout boundary', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final width in [719.0, 720.0]) {
      _setViewport(tester, width);
      await _pump(
        tester,
        BigTextRadioGroup<int>(
          label: '候选模式',
          value: 0,
          options: const {0: '横排', 1: '竖排'},
          onChanged: (_) {},
        ),
      );
      expect(
        tester.widget<Text>(find.text('横排')).style!.fontSize,
        width < 720 ? 20 : 28,
      );
      expect(tester.getSize(_tappables.first).height, greaterThanOrEqualTo(44));
    }
    await _finish(tester);
  });

  testWidgets(
    'hairline grids reflow at cell widths and stay stacked on phone',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      for (final layout in [
        (viewport: 1000.0, width: 639.0, min: 320.0, columns: 1),
        (viewport: 1000.0, width: 640.0, min: 320.0, columns: 2),
        (viewport: 1000.0, width: 960.0, min: 320.0, columns: 3),
        (viewport: 1000.0, width: 879.0, min: 440.0, columns: 1),
        (viewport: 1000.0, width: 880.0, min: 440.0, columns: 2),
        (viewport: 700.0, width: 700.0, min: 320.0, columns: 1),
        (viewport: 390.0, width: 390.0, min: 440.0, columns: 1),
      ]) {
        _setViewport(tester, layout.viewport);
        await _pump(
          tester,
          SizedBox(
            width: layout.width,
            child: HairlineGridSection(
              minCellWidth: layout.min,
              children: [
                for (var i = 0; i < 3; i++)
                  HairlineGridCell(
                    key: ValueKey('cell-$i'),
                    child: const SizedBox(height: 24),
                  ),
              ],
            ),
          ),
        );
        final first = tester.getTopLeft(find.byKey(const ValueKey('cell-0')));
        for (var i = 0; i < 3; i++) {
          final cell = find.byKey(ValueKey('cell-$i'));
          final position = tester.getTopLeft(cell);
          expect(
            tester.getSize(cell).width,
            closeTo(layout.width / layout.columns, .01),
          );
          expect(
            position.dx,
            closeTo(
              first.dx + (i % layout.columns) * layout.width / layout.columns,
              .01,
            ),
          );
          expect(
            position.dy,
            i < layout.columns ? first.dy : greaterThan(first.dy),
          );
        }
        expect(tester.takeException(), isNull);
      }
      await _finish(tester);
    },
  );

  testWidgets('hairline grids stack cells below the shorter column', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    _setViewport(tester, 1000);
    await _pump(
      tester,
      const SizedBox(
        width: 640,
        child: HairlineGridSection(
          minCellWidth: 320,
          children: [
            HairlineGridCell(
              key: ValueKey('cell-0'),
              child: SizedBox(height: 40),
            ),
            HairlineGridCell(
              key: ValueKey('cell-1'),
              child: SizedBox(height: 200),
            ),
            HairlineGridCell(
              key: ValueKey('cell-2'),
              child: SizedBox(height: 40),
            ),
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

  testWidgets('hairline grids align near-equal cells to a shared row top', (
    tester,
  ) async {
    await _pump(
      tester,
      SizedBox(
        width: 640,
        child: HairlineGridSection(
          columnCount: 2,
          children: [
            for (final height in [40.0, 39.5, 40.0, 40.0])
              HairlineGridCell(
                padding: EdgeInsets.zero,
                child: SizedBox(height: height),
              ),
          ],
        ),
      ),
    );
    final finder = find.byType(HairlineGridCell);
    final cells = [for (var i = 0; i < 4; i++) tester.getRect(finder.at(i))];
    expect(cells[1].height, 39.5);
    expect(cells[2].top, 40);
    expect(cells[3].top, 40);
    expect(cells[2].left, cells[0].left);
    expect(cells[3].left, cells[1].left);
    await _finish(tester);
  });

  testWidgets('hairline grids align the last row hairlines', (tester) async {
    await _pump(
      tester,
      const SizedBox(
        width: 640,
        child: HairlineGridSection(
          columnCount: 2,
          children: [
            HairlineGridCell(
              padding: EdgeInsets.zero,
              child: SizedBox(height: 100),
            ),
            HairlineGridCell(
              padding: EdgeInsets.zero,
              child: SizedBox(height: 112),
            ),
          ],
        ),
      ),
    );
    expect(
      tester.renderObject(find.byType(HairlineGridSection)),
      paints
        ..line(p1: const Offset(320, 0), p2: const Offset(320, 112))
        ..line(p1: const Offset(320, 112), p2: const Offset(640, 112))
        ..line(p1: const Offset(0, 112), p2: const Offset(320, 112)),
    );
    expect(tester.getSize(find.byType(HairlineGridCell).first).height, 100);
    await _finish(tester);
  });

  testWidgets('schema switches keep two columns at every available width', (
    tester,
  ) async {
    final controller = ViewController(BridgePlatform.macOs)
      ..schemaSwitches = [
        for (var index = 0; index < 5; index++)
          SchemaSwitchDto(
            schemaId: 'keytao',
            name: 'switch_$index',
            states: index == 3
                ? const [
                    'Disabled',
                    'Simplified characters',
                    'Traditional characters',
                  ]
                : ['Off', 'Switch $index'],
            options: index == 3
                ? const ['off', 'simplified', 'traditional']
                : const [],
            value: 0,
          ),
      ];
    addTearDown(controller.dispose);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final layout in [
      (viewport: const Size(1440, 900), width: 1440.0),
      (viewport: const Size(390, 844), width: 179.0),
      (viewport: const Size(390, 844), width: 390.0),
      (viewport: const Size(2560, 900), width: 2560.0),
      (viewport: const Size(1440, 900), width: 639.0),
      (viewport: const Size(1440, 900), width: 640.0),
      (viewport: const Size(719, 900), width: 719.0),
      (viewport: const Size(720, 900), width: 640.0),
    ]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = layout.viewport;
      await _pump(
        tester,
        SizedBox(
          width: layout.width,
          child: SchemaSwitchesSection(controller: controller),
        ),
      );
      final rows = find.byType(SettingRow);
      expect(rows, findsNWidgets(5));
      expect(find.byType(ChoiceSetting<int>), findsOneWidget);
      final first = tester.getRect(rows.first);
      final second = tester.getRect(rows.at(1));
      expect(second.left, greaterThanOrEqualTo(first.right));
      expect(second.top, first.top);
      for (var index = 0; index < 5; index++) {
        final position = tester.getTopLeft(rows.at(index));
        expect(
          position.dx,
          closeTo(index.isEven ? first.left : second.left, .01),
        );
        expect(
          position.dy,
          closeTo(tester.getTopLeft(rows.at(index ~/ 2 * 2)).dy, .01),
        );
        if (index >= 2) {
          expect(
            position.dy,
            greaterThan(tester.getTopLeft(rows.at(index - 2)).dy),
          );
        }
      }
      expect(tester.widget<Table>(find.byType(Table).last).border, isNull);
      expect(
        tester.getSize(rows.last).width,
        lessThanOrEqualTo(layout.width / 2),
      );
      expect(tester.takeException(), isNull);
    }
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
          builder: (context) => ActionButton(
            'Open',
            onPress: () {
              result = showFDialog<bool>(
                context: context,
                builder: (context, _, animation) {
                  dialogPalette = AppPalette.of(context);
                  return AppDialog(
                    title: 'Dialog',
                    animation: animation,
                    actions: [
                      ActionButton(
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
    expect(dialogPalette, same(page));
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
        child: const ActionButton(
          '使用中',
          success: true,
          icon: AppIcons.check,
        ),
      );
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: home,
        ),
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
      final shape = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(FButton),
              matching: find.byType(DecoratedBox),
            ),
          )
          .map((box) => box.decoration)
          .whereType<ShapeDecoration>()
          .singleWhere((decoration) => decoration.color != null);
      final fill = shape.color!;
      final textContext = tester.element(find.text('使用中'));
      expect(
        DefaultTextStyle.of(textContext).style.color,
        ChromeAccent.readableOn(ChromeAccent.defaultColor, fill),
      );
      await _finish(tester);
    });
  }
}
