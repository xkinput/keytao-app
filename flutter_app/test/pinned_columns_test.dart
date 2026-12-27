import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/skin/pinned_columns.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  Future<void> open(WidgetTester tester, {double height = 800}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(1200, height);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: PageScaffold(
          title: 'Page',
          sliver: PinnedColumns(
            columns: [
              (
                flex: 7,
                pinned: const SizedBox(key: ValueKey('left'), height: 200),
                body: Column(
                  children: [
                    for (var row = 0; row < 40; row++)
                      SizedBox(
                        height: 50,
                        child: AppButton('Row $row', onPress: () {}),
                      ),
                  ],
                ),
              ),
              (
                flex: 5,
                pinned: const SizedBox(key: ValueKey('right'), height: 304),
                body: const SizedBox(key: ValueKey('short'), height: 100),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Rect rect(WidgetTester tester, String key) =>
      tester.getRect(find.byKey(ValueKey(key)));

  testWidgets('both previews stay to the end next to a longer column', (
    tester,
  ) async {
    await open(tester);
    expect(rect(tester, 'left').top, 80);
    expect(rect(tester, 'right').top, 80);
    expect(rect(tester, 'right').left, rect(tester, 'left').right + 24);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);
    for (final offset in [4.0, 9.0, 700.0, scroll.position.maxScrollExtent]) {
      scroll.position.jumpTo(offset);
      await tester.pump();
      expect(rect(tester, 'left').top, 80, reason: 'left at $offset');
      expect(rect(tester, 'right').top, 80, reason: 'right at $offset');
    }
    // The row under the preview is behind it and takes no tap.
    await tester.tapAt(rect(tester, 'left').center);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a low window lets the previews scroll away', (tester) async {
    await open(tester, height: 560);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);
    scroll.position.jumpTo(300);
    await tester.pump();
    expect(rect(tester, 'left').bottom, lessThan(72));
  });

  for (final offset in [0.0, 400.0]) {
    testWidgets('Tab goes down one column and then the other from $offset', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);
      Widget button(String name) =>
          SizedBox(height: 50, child: AppButton(name, onPress: () {}));
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          home: PageScaffold(
            title: 'Page',
            sliver: PinnedColumns(
              columns: [
                for (final side in ['left', 'right'])
                  (
                    flex: 1,
                    pinned: button('$side pinned'),
                    body: Column(
                      children: [
                        for (var row = 0; row < 30; row++) button('$side $row'),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position
          .jumpTo(offset);
      await tester.pump();
      Focus.of(tester.element(find.text('left pinned'))).requestFocus();
      await tester.pump();
      final order = <String>[];
      for (var step = 0; step < 62; step++) {
        final button = FocusManager.instance.primaryFocus!.context!
            .findAncestorWidgetOfExactType<AppButton>()!;
        order.add(button.label);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(order, [
        for (final side in ['left', 'right']) ...[
          '$side pinned',
          for (var row = 0; row < 30; row++) '$side $row',
        ],
      ]);
    });
  }

  testWidgets('the focus never stays behind a preview', (tester) async {
    await open(tester);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);
    scroll.position.jumpTo(900);
    await tester.pump();
    Focus.of(tester.element(find.text('Row 20'))).requestFocus();
    await tester.pump();
    for (var step = 0; step < 12; step++) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      final focus = FocusManager.instance.primaryFocus!;
      expect(focus.rect.top, greaterThanOrEqualTo(280), reason: 'step $step');
    }
  });
}
