import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/components/surface.dart' show FloatingSurface;
import 'package:keytao/src/ui/features/skin/candidate_panel_preview.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'component_gallery.dart';
import 'view_fixture.dart';

void main() {
  void window(WidgetTester tester, Size size) {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
  }

  Future<void> show(
    WidgetTester tester,
    Widget child, {
    BridgePlatform platform = BridgePlatform.macOs,
    bool glass = true,
  }) => tester.pumpWidget(
    KeyTaoTheme(
      platform: platform,
      glass: glass,
      home: AmbientGround(child: Center(child: child)),
    ),
  );

  Future<void> tab(WidgetTester tester) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }

  /// The ring as it is painted around [of].
  PaintPattern ring(WidgetTester tester, Finder of) {
    final color = AppPalette.of(tester.element(of)).focus;
    return paints..something((method, arguments) {
      if (method != #drawPath) return false;
      final paint = arguments[1] as Paint;
      return paint.style == PaintingStyle.stroke &&
          paint.strokeWidth == 2 &&
          paint.color.toARGB32() == color.toARGB32();
    });
  }

  Finder outline(Finder of) =>
      find.descendant(of: of, matching: find.byType(FFocusedOutline)).first;

  group('focus, keyboard and semantics', () {
    testWidgets('button', (tester) async {
      final handle = tester.ensureSemantics();
      var presses = 0;
      await show(tester, AppButton('部署', onPress: () => presses++));
      final button = find.byType(AppButton);
      expect(outline(button), isNot(ring(tester, find.text('部署'))));
      await tab(tester);
      expect(outline(button), ring(tester, find.text('部署')));
      expect(
        tester.getSemantics(find.bySemanticsLabel('部署')),
        isSemantics(
          label: '部署',
          isButton: true,
          hasEnabledState: true,
          isEnabled: true,
          isFocusable: true,
          isFocused: true,
          hasTapAction: true,
        ),
      );
      for (final key in [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.space,
        LogicalKeyboardKey.numpadEnter,
      ]) {
        await tester.sendKeyEvent(key);
      }
      expect(presses, 3);

      // Disabled and busy buttons keep their name and take no press.
      for (final button in [
        const AppButton('部署', onPress: null),
        AppButton('部署', busy: true, onPress: () => presses++),
      ]) {
        await show(tester, button);
        await tester.tap(find.text('部署'));
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          tester.getSemantics(find.bySemanticsLabel('部署')),
          isSemantics(label: '部署', isButton: true, isEnabled: false),
        );
      }
      expect(presses, 3);
      handle.dispose();
    });

    testWidgets('icon button', (tester) async {
      final handle = tester.ensureSemantics();
      var on = false;
      await show(
        tester,
        StatefulBuilder(
          builder: (context, setState) => AppIconButton(
            AppIcons.lock,
            label: '固定',
            toggled: on,
            onPress: () => setState(() => on = !on),
          ),
        ),
      );
      final button = find.byType(AppIconButton);
      final semantics = find.bySemanticsLabel('固定');
      expect(
        tester.getSemantics(semantics),
        isSemantics(
          label: '固定',
          isButton: true,
          hasToggledState: true,
          isToggled: false,
          hasTapAction: true,
        ),
      );
      await tab(tester);
      expect(outline(button), ring(tester, find.byIcon(AppIcons.lock)));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(tester.getSemantics(semantics), isSemantics(isToggled: true));

      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(button));
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('固定'), findsOneWidget, reason: 'tooltip');
      await mouse.removePointer();
      await tester.pumpAndSettle();
      handle.dispose();
    });

    testWidgets('switch', (tester) async {
      final handle = tester.ensureSemantics();
      var value = false;
      await show(
        tester,
        StatefulBuilder(
          builder: (context, setState) => AppSwitch(
            label: '自动上屏',
            value: value,
            onChanged: (next) => setState(() => value = next),
          ),
        ),
      );
      final node = find.bySemanticsLabel('自动上屏');
      expect(
        tester.getSemantics(node),
        isSemantics(
          label: '自动上屏',
          isButton: false,
          hasToggledState: true,
          isToggled: false,
          isEnabled: true,
          isFocusable: true,
          hasTapAction: true,
        ),
      );
      await tab(tester);
      expect(
        outline(find.byType(AppSwitch)),
        ring(tester, find.byType(AnimatedAlign)),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(value, isTrue);
      expect(tester.getSemantics(node), isSemantics(isToggled: true));

      await show(
        tester,
        const AppSwitch(label: '自动上屏', value: true, onChanged: null),
      );
      expect(
        tester.getSemantics(node),
        isSemantics(label: '自动上屏', isToggled: true, isEnabled: false),
      );
      handle.dispose();
    });

    testWidgets('segmented', (tester) async {
      final handle = tester.ensureSemantics();
      var value = '横排';
      await show(
        tester,
        StatefulBuilder(
          builder: (context, setState) => Segmented(
            label: '候选排列',
            options: const {'横排': '横排', '竖排': '竖排', '自动': '自动'},
            value: value,
            onChanged: (next) => setState(() => value = next),
          ),
        ),
      );
      expect(find.bySemanticsLabel('候选排列'), findsOneWidget);
      SemanticsNode option(String name) =>
          tester.getSemantics(find.bySemanticsLabel(name));
      expect(
        option('横排'),
        isSemantics(
          label: '横排',
          hasCheckedState: true,
          isChecked: true,
          isInMutuallyExclusiveGroup: true,
          isFocusable: true,
          hasTapAction: true,
        ),
      );
      expect(option('竖排'), isSemantics(isChecked: false));

      // One stop for the whole group; arrows move the choice and wrap.
      await tab(tester);
      expect(
        outline(find.byType(Pressable).first),
        ring(tester, find.byType(Segmented<String>)),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(value, '竖排');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(value, '自动');
      expect(option('自动'), isSemantics(isChecked: true));

      // On a hero card only the text of the card itself is a step stronger.
      await show(
        tester,
        AppCard(
          look: CardLook.hero,
          children: [
            Segmented(
              label: '状态',
              options: const {true: '中', false: '英'},
              value: true,
              onChanged: (_) {},
            ),
          ],
        ),
      );
      final other = find.text('英').last;
      expect(
        tester.widget<Text>(other).style!.color,
        AppPalette.of(tester.element(other)).mutedControl,
      );
      handle.dispose();
    });

    testWidgets('select with a pointer', (tester) async {
      final handle = tester.ensureSemantics();
      var value = 6;
      await show(
        tester,
        StatefulBuilder(
          builder: (context, setState) => AppSelect(
            label: '候选个数',
            options: {for (var n = 3; n <= 9; n++) n: '$n 个'},
            value: value,
            onChanged: (next) => setState(() => value = next),
          ),
        ),
      );
      final trigger = find.bySemanticsLabel('候选个数：6 个');
      expect(
        tester.getSemantics(trigger),
        isSemantics(
          isButton: true,
          hasExpandedState: true,
          isExpanded: false,
          hasTapAction: true,
        ),
      );
      await tab(tester);
      expect(
        outline(find.byType(AppSelect<int>)),
        ring(tester, find.text('6 个')),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(tester.getSemantics(trigger), isSemantics(isExpanded: true));
      expect(
        tester.getSemantics(find.bySemanticsLabel('6 个')),
        isSemantics(isChecked: true, isInMutuallyExclusiveGroup: true),
      );
      // Starts on the current choice.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(value, 7);
      expect(find.text('9 个'), findsNothing);

      // Back on the trigger: Esc closes without a choice.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('9 个'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('9 个'), findsNothing);
      expect(value, 7);
      handle.dispose();
    });

    testWidgets('select on a phone opens a sheet', (tester) async {
      final handle = tester.ensureSemantics();
      window(tester, const Size(390, 844));
      var value = 6;
      await show(
        tester,
        platform: BridgePlatform.android,
        StatefulBuilder(
          builder: (context, setState) => AppSelect(
            label: '候选个数',
            options: {for (var n = 3; n <= 9; n++) n: '$n 个'},
            value: value,
            onChanged: (next) => setState(() => value = next),
          ),
        ),
      );
      final box = tester.getRect(find.byType(AppSelect<int>));
      expect(box.height, 44);
      expect(
        tester.getSemantics(find.byType(AppSelect<int>)).rect.height,
        greaterThanOrEqualTo(44),
      );
      await tester.tapAt(box.topCenter + const Offset(0, .5));
      await tester.pumpAndSettle();
      expect(find.text('候选个数'), findsOneWidget);
      expect(
        tester.getBottomLeft(find.byType(DialogPane)).dy,
        greaterThan(830),
      );
      await tester.tap(find.text('4 个'));
      await tester.pumpAndSettle();
      expect(value, 4);
      expect(find.byType(DialogPane), findsNothing);
      handle.dispose();
    });

    testWidgets('slider', (tester) async {
      final handle = tester.ensureSemantics();
      var value = 18.0;
      final saved = <double>[];
      await show(
        tester,
        platform: BridgePlatform.ios,
        SizedBox(
          width: 320,
          child: StatefulBuilder(
            builder: (context, setState) => AppSlider(
              label: '候选字号',
              value: value,
              min: 12,
              max: 32,
              format: (value) => '${value.round()} 号',
              onChanged: (next) => setState(() => value = next),
              onChangeEnd: saved.add,
            ),
          ),
        ),
      );
      expect(
        tester.getSemantics(find.byType(Slider)),
        isSemantics(label: '候选字号', value: '18 号', isSlider: true),
      );
      await tab(tester);
      expect(find.byType(FFocusedOutline), ring(tester, find.byType(Slider)));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(value, 19);

      // A finger hits the track 44 high, not only the thin line.
      final track = tester.getRect(find.byType(Slider));
      expect(track.height, 44);
      await tester.tapAt(track.topRight + const Offset(-1, 2));
      await tester.pump();
      expect(value, 32);
      expect(saved.last, 32);
      handle.dispose();
    });

    testWidgets('text field', (tester) async {
      final handle = tester.ensureSemantics();
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      final sent = <String>[];
      Future<void> field({String? error}) => show(
        tester,
        SizedBox(
          width: 320,
          child: AppTextField(
            label: '邮箱',
            controller: controller,
            error: error,
            trailing: AppIconButton(AppIcons.x, label: '清除', onPress: () {}),
            onSubmitted: sent.add,
          ),
        ),
      );
      await field();
      expect(
        tester.getSemantics(find.byType(EditableText)),
        isSemantics(label: '邮箱', isTextField: true, isEnabled: true),
      );
      expect(
        tester.getSemantics(find.bySemanticsLabel('清除')),
        isSemantics(label: '清除', isButton: true, isTextField: false),
      );
      await field(error: '格式不正确');
      expect(find.text('格式不正确'), findsOneWidget);

      // Enter while the input method still composes belongs to it.
      await tester.showKeyboard(find.byType(EditableText));
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'jm',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2),
        ),
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(sent, isEmpty);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '键',
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(sent, ['键']);
      handle.dispose();
    });
  });

  testWidgets('a slider follows the finger while its value stays behind', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    var value = 12.0;
    late StateSetter set;
    final heard = <double>[], saved = <double>[];
    await show(
      tester,
      SizedBox(
        width: 320,
        child: StatefulBuilder(
          builder: (context, setState) {
            set = setState;
            return AppSlider(
              label: '字号',
              semanticsLabel: '候选字号',
              value: value,
              min: 12,
              max: 32,
              format: (value) => '${value.round()} 号',
              onChanged: heard.add,
              onChangeEnd: saved.add,
            );
          },
        ),
      ),
    );
    double shown() => tester.widget<Slider>(find.byType(Slider)).value;
    final track = tester.getRect(find.byType(Slider));
    final finger = await tester.startGesture(track.centerLeft);
    await finger.moveTo(track.center);
    await tester.pump();
    expect(heard.last, 22);
    expect(shown(), 22);
    expect(find.text('22 号'), findsOneWidget);
    // Something else changes on the page: the thumb stays under the finger.
    set(() {});
    await tester.pump();
    expect(shown(), 22);
    await finger.moveTo(track.centerRight);
    await tester.pump();
    expect(shown(), 32);
    await finger.up();
    await tester.pump();
    // From here on the page decides, also when it refuses.
    expect(saved, [32]);
    expect(shown(), 12);
    set(() => value = 20);
    await tester.pump();
    expect(shown(), 20);
    expect(
      tester.getSemantics(find.byType(Slider)),
      isSemantics(label: '候选字号', value: '20 号', isSlider: true),
    );
    await tester.pumpAndSettle();
    handle.dispose();
  });

  testWidgets('a disabled slider dims its track and keeps label and value ink', (
    tester,
  ) async {
    await show(
      tester,
      const SizedBox(
        width: 320,
        child: AppSlider(
          label: '字号',
          value: 12,
          min: 12,
          max: 32,
          onChanged: null,
        ),
      ),
    );
    final palette = AppPalette.of(tester.element(find.text('字号')));
    expect(tester.widget<Text>(find.text('字号')).style!.color, palette.ink);
    expect(
      tester.widget<Text>(find.text('12')).style!.color,
      palette.mutedControl,
    );
    final opacity = tester.widget<Opacity>(
      find.ancestor(of: find.byType(Slider), matching: find.byType(Opacity)),
    );
    expect(opacity.opacity, .4);
  });

  testWidgets('a switch keeps the keyboard focus while it is saved', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    var value = false, saving = false;
    late StateSetter set;
    await show(
      tester,
      StatefulBuilder(
        builder: (context, setState) {
          set = setState;
          void change(bool next) => setState(() {
            value = next;
            saving = true;
          });
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppButton('前', onPress: () {}),
              AppSwitch(
                label: '自动上屏',
                value: value,
                onChanged: saving ? null : change,
              ),
              AppButton('后', onPress: () {}),
            ],
          );
        },
      ),
    );
    FocusNode focus(String text) =>
        Focus.of(tester.element(find.text(text, skipOffstage: false)));
    final node = find.bySemanticsLabel('自动上屏').first;
    await tab(tester);
    await tab(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect((value, saving), (true, true));
    final off = isSemantics(
      label: '自动上屏',
      hasToggledState: true,
      isToggled: true,
      hasEnabledState: true,
      isEnabled: false,
      isFocused: true,
      hasTapAction: false,
    );
    expect(tester.getSemantics(node), off);
    // Off is off: neither a key nor a click changes it.
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.tap(find.byType(AppSwitch));
    await tester.pumpAndSettle();
    expect(value, isTrue);
    expect(
      tester
          .widget<Opacity>(
            find.descendant(
              of: find.byType(AppSwitch),
              matching: find.byType(Opacity),
            ),
          )
          .opacity,
      .4,
    );
    set(() => saving = false);
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(node),
      isSemantics(isEnabled: true, isFocused: true, hasTapAction: true),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(value, isFalse);

    // Tab goes on from it, and back it skips a switch that is off.
    await tab(tester);
    expect(focus('后').hasPrimaryFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
    await tab(tester);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
    expect(focus('前').hasPrimaryFocus, isTrue);
    await tester.pump(const Duration(seconds: 1));
    handle.dispose();
  });

  group('segmented', () {
    /// The names on screen that lie in a box smaller than their text.
    List<String> cut(WidgetTester tester) => [
      for (final element in find.byType(RichText).evaluate())
        if (element.renderObject case final RenderParagraph text
            when text.size.width <
                text.getMaxIntrinsicWidth(double.infinity) - .01)
          text.text.toPlainText(),
    ];

    Widget segments(
      List<String> names, {
      bool full = false,
      Set<String> disabled = const {},
      ValueChanged<String>? onChanged,
    }) => Segmented(
      label: '分组',
      options: {for (final name in names) name: name},
      value: names.first,
      full: full,
      disabled: disabled,
      onChanged: onChanged ?? (_) {},
    );

    for (final full in [true, false]) {
      testWidgets('gives every name its room, full: $full', (tester) async {
        const names = ['KeyTao 与系统 6', '内置 12', '图片 3', '我的 2'];
        Future<void> at(double width) => show(
          tester,
          SizedBox(
            width: width,
            child: Align(
              alignment: Alignment.topLeft,
              heightFactor: 1,
              child: segments(names, full: full),
            ),
          ),
        );
        double middle(String name) => tester.getCenter(find.text(name).last).dy;
        Rect tray() => tester.getRect(find.byType(Segmented<String>));

        // An equal share would be too little for the first one.
        await at(480);
        expect(cut(tester), isEmpty);
        expect(tray().width, full ? 480 : lessThan(480));
        expect(tray().height, 32);
        final widths = [
          for (final name in names)
            tester.getSize(find.bySemanticsLabel(name)).width,
        ];
        expect(widths.first, greaterThan(widths.last + 40));
        expect(widths.reduce((a, b) => a + b), closeTo(tray().width - 8, .01));

        // On one line nothing fits: more lines, and still no cut name.
        await at(280);
        expect(cut(tester), isEmpty);
        expect(tray().width, lessThanOrEqualTo(280));
        expect(tray().height, 64);
        expect(middle(names.last), greaterThan(middle(names.first)));
        for (final name in names) {
          final box = tester.getRect(find.bySemanticsLabel(name));
          expect(tray().contains(box.topLeft), isTrue);
          expect(tray().right, greaterThanOrEqualTo(box.right));
        }
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('can measure itself for the layout around it', (tester) async {
      await show(
        tester,
        SizedBox(
          width: 200,
          child: IntrinsicHeight(
            child: segments(const ['KeyTao 与系统', '内置主题', '图片'], full: true),
          ),
        ),
      );
      expect(tester.getSize(find.byType(Segmented<String>)).height, 64);
      await show(
        tester,
        IntrinsicWidth(child: segments(const ['中', '英文'], full: true)),
      );
      // 48 at least with the 4 of the tray, or the text with 12 on both sides
      // and the 4 at the other end.
      expect(
        tester.getSize(find.byType(Segmented<String>)).width,
        closeTo(48 + 28 + 24 + 4, 1),
      );
    });

    testWidgets('can switch one option off', (tester) async {
      final handle = tester.ensureSemantics();
      final chosen = <String>[];
      await show(
        tester,
        segments(
          const ['横排', '竖排', '隐藏'],
          disabled: const {'竖排'},
          onChanged: chosen.add,
        ),
      );
      expect(
        tester.getSemantics(find.bySemanticsLabel('竖排')),
        isSemantics(label: '竖排', isChecked: false, isEnabled: false),
      );
      expect(
        tester.widget<Text>(find.text('竖排').last).style!.color,
        AppPalette.of(tester.element(find.text('竖排').last)).unselected,
      );
      await tester.tap(find.text('竖排').last, warnIfMissed: false);
      expect(chosen, isEmpty);
      await tab(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      expect(chosen, ['隐藏']);
      handle.dispose();
    });
  });

  testWidgets('the touch size of Android makes no row higher', (tester) async {
    window(tester, const Size(390, 844));
    final heights = <double>[];
    for (final platform in [BridgePlatform.ios, BridgePlatform.android]) {
      final options = {
        for (final name in ['横排', '竖排']) name: name,
      };
      final rows = [
        SettingTile(
          label: '候选个数',
          control: AppSelect(
            label: '候选个数',
            options: options,
            value: '横排',
            onChanged: (_) {},
          ),
        ),
        SettingTile(
          label: '震动',
          control: AppSwitch(label: '震动', value: true, onChanged: (_) {}),
        ),
        SettingTile.stacked(
          below: AppSlider(
            label: '字号',
            value: 12,
            min: 12,
            max: 32,
            onChanged: (_) {},
          ),
        ),
        SegmentedTile(
          label: '排列',
          options: options,
          value: '横排',
          onChanged: (_) {},
        ),
        SegmentedTile(
          label: '排列',
          description: '候选',
          options: options,
          value: '横排',
          onChanged: (_) {},
        ),
      ];
      await show(
        tester,
        platform: platform,
        Column(mainAxisSize: MainAxisSize.min, children: rows),
      );
      await tester.pumpAndSettle();
      heights.addAll([
        for (final row in rows) tester.getSize(find.byWidget(row)).height,
      ]);
    }
    expect(heights.sublist(5), heights.sublist(0, 5));
  });

  testWidgets('every control of Android has 48 to touch', (tester) async {
    window(tester, const Size(390, 844));
    final handle = tester.ensureSemantics();
    final empty = TextEditingController();
    final filled = TextEditingController(text: '键道');
    final note = TextEditingController();
    addTearDown(empty.dispose);
    addTearDown(filled.dispose);
    addTearDown(note.dispose);
    final chosen = <String>[];
    final dragged = <double>[];
    final search = AppSearchField(label: '搜索', controller: empty);
    final found = AppSearchField(
      label: '搜索结果',
      controller: filled,
      clearButton: true,
    );
    final field = AppTextField(
      label: '名称',
      hideLabel: true,
      controller: note,
      trailing: AppIconButton(AppIcons.x, label: '清除', onPress: () {}),
    );
    final segments = Segmented(
      label: '排列',
      options: const {'a': '横排', 'b': '竖排'},
      value: 'a',
      onChanged: chosen.add,
    );
    final slider = AppSlider(
      label: '字号',
      value: 12,
      min: 12,
      max: 32,
      onChanged: dragged.add,
    );
    final rest = [
      AppButton('按钮', onPress: () {}),
      AppButton('小按钮', small: true, onPress: () {}),
      AppIconButton(AppIcons.x, label: '图标', small: true, onPress: () {}),
      AppSwitch(label: '开关', value: true, onChanged: (_) {}),
      AppCheckbox(label: '勾选', value: true, onChanged: (_) {}),
      AppFilterChip(label: '筛选', selected: true, onChanged: (_) {}),
      AppSelect(
        label: '选择',
        options: const {1: '一'},
        value: 1,
        onChanged: (_) {},
      ),
    ];
    await show(
      tester,
      platform: BridgePlatform.android,
      SizedBox(
        width: 358,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s8,
          children: [search, found, field, segments, slider, ...rest],
        ),
      ),
    );
    await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
    Rect box(Widget of) => tester.getRect(find.byWidget(of));
    expect(box(search).height, 44);
    // Trailing controls sit inside the 1 px top and bottom borders (44 + 2 = 46).
    expect(box(found).height, 46);
    expect(box(field).height, 46);
    expect(box(segments).height, 44);
    for (final control in rest) {
      expect(box(control).height, greaterThanOrEqualTo(44));
    }

    // Every control's owning semantics node is at least 44x44 on Android.
    for (final (name, finder) in <(String, Finder)>[
      ('search', find.byWidget(search)),
      ('found', find.byWidget(found)),
      ('found-clear', find.bySemanticsLabel('清除搜索')),
      ('field', find.byWidget(field)),
      ('field-clear', find.bySemanticsLabel('清除')),
      ('segment-a', find.bySemanticsLabel('横排')),
      ('segment-b', find.bySemanticsLabel('竖排')),
      ('slider', find.byWidget(slider)),
      for (final control in rest)
        ('${control.runtimeType}', find.byWidget(control)),
    ]) {
      final node = tester.getSemantics(finder);
      expect(
        node.rect.width,
        greaterThanOrEqualTo(44),
        reason: '$name semantics width (rect=${node.rect})',
      );
      expect(
        node.rect.height,
        greaterThanOrEqualTo(44),
        reason: '$name semantics height (rect=${node.rect})',
      );
    }

    // Taps inside the drawn 44 px area work; nothing outside reacts.
    for (final (dy, name) in [(.5, 'b'), (43.5, 'b')]) {
      final place = tester.getRect(find.bySemanticsLabel('竖排'));
      await tester.tapAt(Offset(place.center.dx, box(segments).top + dy));
      expect(chosen.last, name);
    }
    expect(chosen, hasLength(2));
    for (final (field, dy) in [(search, .5), (found, 43.5)]) {
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await tester.tapAt(box(field).topCenter + Offset(0, dy));
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        tester
            .widget<EditableText>(
              find.descendant(
                of: find.byWidget(field),
                matching: find.byType(EditableText),
              ),
            )
            .focusNode
            .hasFocus,
        isTrue,
      );
    }
    final track = tester.getRect(find.byType(Slider));
    expect(track.height, 44);
    await tester.tapAt(track.topRight + const Offset(-1, .5));
    expect(dragged.last, 32);
    await tester.pumpAndSettle();
    handle.dispose();
  });

  group('preview stage', () {
    Future<Size> size(WidgetTester tester, Widget stage) async {
      await show(tester, SizedBox(width: 358, child: stage));
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.takeException(), isNull);
      return tester.getSize(find.byType(PreviewStage));
    }

    testWidgets('keeps its size for any child and while loading', (
      tester,
    ) async {
      final controls = [
        AppIconButton(AppIcons.refresh, label: '刷新', onPress: () {}),
      ];
      for (final child in const [
        SizedBox(width: 20, height: 20),
        SizedBox(width: 390, height: 268),
        SizedBox(width: 390, height: 900),
        SizedBox(width: 2000, height: 40),
        null,
      ]) {
        for (final loading in [child == null, true]) {
          expect(
            await size(
              tester,
              PreviewStage.keyboard(
                controls: controls,
                loading: loading,
                child: child,
              ),
            ),
            const Size(358, 304),
            reason: 'keyboard $child $loading',
          );
          if (child != null && !loading) {
            final stage = tester.getRect(find.byType(PreviewStage));
            final shown = tester.getRect(find.byWidget(child));
            expect(stage.expandToInclude(shown), stage, reason: '$child');
            expect(shown.center.dx, closeTo(stage.center.dx, .01));
          }
          expect(
            await size(
              tester,
              PreviewStage.candidate(loading: loading, child: child),
            ),
            const Size(358, 200),
            reason: 'candidate $child $loading',
          );
        }
      }
    });

    testWidgets('gives a keyboard the whole width if its shape allows', (
      tester,
    ) async {
      // As the real preview: it has the proportions of the phone.
      for (final (ratio, width) in [(1.6, 340.0), (1.2, null)]) {
        final child = AspectRatio(aspectRatio: ratio, child: const Text('键'));
        await size(tester, PreviewStage.keyboard(child: child));
        final stage = tester.getRect(find.byType(PreviewStage));
        final shown = tester.getRect(find.byWidget(child));
        expect(shown.center.dx, closeTo(stage.center.dx, .01));
        if (width != null) {
          expect(shown.width, closeTo(width, .01));
        } else {
          expect(shown.bottom, closeTo(stage.bottom - 9, .01));
        }
      }
    });

    testWidgets('fits the real previews', (tester) async {
      final controller = ViewController(BridgePlatform.macOs);
      addTearDown(controller.dispose);
      for (final fontSize in [14.0, 32.0]) {
        final theme = controller.resolveCandidatePanelPreview(
          colorScheme: UiColorSchemeDto.light,
          accentColor: '#3B73D9',
          fontSize: fontSize,
          systemDark: false,
        );
        for (final orientation in PanelOrientationDto.values) {
          for (final count in [3, 10]) {
            final panel = CandidatePanelPreview(
              theme: theme,
              orientation: orientation,
              candidateCount: count,
              showPreedit: true,
            );
            expect(
              await size(tester, PreviewStage.candidate(child: panel)),
              const Size(358, 200),
              reason: '$fontSize $orientation $count',
            );
            final stage = tester.getRect(find.byType(PreviewStage));
            final shown = tester.getRect(find.byType(CandidatePanelPreview));
            expect(stage.expandToInclude(shown), stage);
          }
        }
        for (final candidates in [false, true]) {
          final keyboard = CandidatePanelPreview(
            theme: theme,
            keyboard: true,
            showKeyboardCandidates: candidates,
            showPreedit: false,
          );
          expect(
            await size(tester, PreviewStage.keyboard(child: keyboard)),
            const Size(358, 304),
          );
          final stage = tester.getRect(find.byType(PreviewStage));
          final shown = tester.getRect(find.byType(CandidatePanelPreview));
          expect(stage.expandToInclude(shown), stage);
        }
      }
    });
  });

  for (final (flag, features) in const [
    ('disableAnimations', FakeAccessibilityFeatures(disableAnimations: true)),
    ('reduceMotion', FakeAccessibilityFeatures(reduceMotion: true)),
  ]) {
    testWidgets('$flag: nothing moves and nothing repeats', (tester) async {
      var value = false;
      late StateSetter set;
      Widget page() => StatefulBuilder(
        builder: (context, setState) {
          set = setState;
          return SizedBox(
            width: 400,
            child: Column(
              children: [
                AppSwitch(label: '开关', value: value, onChanged: (_) {}),
                Segmented(
                  label: '排列',
                  options: const {false: '横排', true: '竖排'},
                  value: value,
                  onChanged: (_) {},
                ),
                const AppProgress(label: '正在部署'),
                const Skeleton(),
                const Spinner(size: 16),
                PreviewStage.candidate(loading: true, child: null),
              ],
            ),
          );
        },
      );
      await show(tester, page());
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.binding.hasScheduledFrame, isTrue);

      tester.platformDispatcher.accessibilityFeaturesTestValue = features;
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pumpWidget(const SizedBox());
      await show(tester, page());
      await tester.pumpAndSettle(const Duration(milliseconds: 16));

      final thumb = find.descendant(
        of: find.byType(AnimatedAlign),
        matching: find.byType(AnimatedContainer),
      );
      final off = tester.getCenter(thumb);
      set(() => value = true);
      await tester.pump();
      await tester.pump();
      final on = tester.getCenter(thumb);
      expect(on.dx, greaterThan(off.dx + 10));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getCenter(thumb), on);
      expect(tester.binding.hasScheduledFrame, isFalse);
    });
  }

  group('page', () {
    Iterable<BackdropFilter> blurs(WidgetTester tester) => tester
        .widgetList<BackdropFilter>(find.byType(BackdropFilter))
        .where((filter) => filter.enabled);
    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    testWidgets('never blurs more than three regions', (tester) async {
      window(tester, const Size(390, 844));
      await tester.pumpWidget(galleryApp(phone: true));
      await settle(tester);
      expect(blurs(tester), hasLength(1), reason: 'only the bar at rest');

      final scroll = tester.state<ScrollableState>(
        find.byType(Scrollable).first,
      );
      scroll.position.jumpTo(500);
      await settle(tester);
      expect(blurs(tester), hasLength(3), reason: 'header, stage, bar');

      final gallery = tester.state<ComponentGalleryState>(
        find.byType(ComponentGallery),
      )..toast();
      await settle(tester);
      expect(
        blurs(tester),
        hasLength(3),
        reason: 'solid beside a pinned stage',
      );

      start(gallery.dialog());
      await settle(tester);
      expect(blurs(tester), hasLength(1), reason: 'the sheet alone');
      Navigator.of(tester.element(find.byType(DialogPane))).pop();
      await settle(tester);
      expect(blurs(tester), hasLength(3));

      final more = find.byIcon(AppIcons.dots).hitTestable().first;
      await tester.tap(more);
      await settle(tester);
      expect(find.text('分享'), findsOneWidget);
      expect(blurs(tester).length, lessThanOrEqualTo(1), reason: 'menu');

      await tester.pumpWidget(galleryApp(phone: true, glass: false));
      await settle(tester);
      expect(blurs(tester), isEmpty, reason: 'the one switch');
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('header scrolls away on a phone, the stage stays', (
      tester,
    ) async {
      window(tester, const Size(390, 844));
      await tester.pumpWidget(galleryApp(phone: true));
      await settle(tester);
      final stage = find.byType(PreviewStage);
      final first = tester.getRect(stage);
      expect(first.height, 304);

      Future<void> drag(double by) async {
        await tester.dragFrom(const Offset(195, 650), Offset(0, by));
        await settle(tester);
      }

      final below = tester.getRect(
        find
            .descendant(
              of: find.byType(PageScaffold),
              matching: find.byWidgetPredicate(
                (widget) => widget is Column && widget.spacing == AppSpace.s32,
              ),
            )
            .first,
      );
      expect(below.top - first.bottom, AppSpace.s32);

      await drag(-400);
      expect(tester.getRect(stage).top, 8);
      expect(tester.getRect(stage).size, first.size);
      await drag(120);
      expect(tester.getRect(stage).top, 56 + 8);
      final title = find.text('组件演示');
      expect(tester.getRect(title).center.dy, 28);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('the keyboard of a phone never covers the field', (
      tester,
    ) async {
      window(tester, const Size(390, 844));
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.ios,
          home: AmbientGround(
            child: PageScaffold(
              title: '试打',
              children: [
                const SizedBox(height: 600),
                AppTextField(label: '试打', controller: controller),
              ],
            ),
          ),
        ),
      );
      await tester.showKeyboard(find.byType(EditableText));
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await settle(tester);
      expect(
        tester.getRect(find.byType(AppTextField)).bottom,
        lessThanOrEqualTo(844 - 320),
      );
    });

    testWidgets('a banner that comes or goes leaves the page as it is', (
      tester,
    ) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      Future<void> page({Widget? banner}) => show(
        tester,
        PageScaffold(
          title: '试打',
          banner: banner,
          children: [AppTextField(label: '试打', controller: controller)],
        ),
      );
      await page();
      final field = find.byType(EditableText);
      final state = tester.state<EditableTextState>(field);
      await tester.showKeyboard(field);
      for (final banner in [const NoticeBanner(title: '提示'), null]) {
        await page(banner: banner);
        await settle(tester);
        expect(tester.state(field), same(state));
        expect(state.widget.focusNode.hasFocus, isTrue);
      }
    });

    testWidgets('a banner puts large buttons below its text', (tester) async {
      window(tester, const Size(1400, 900));
      // An update that could not be installed: most and longest buttons.
      Future<bool> beside(double width, double scale) async {
        await show(
          tester,
          MediaQuery.withClampedTextScaling(
            minScaleFactor: scale,
            maxScaleFactor: scale,
            child: SizedBox(
              width: width,
              child: NoticeBanner(
                tone: Tone.error,
                title: '安装失败',
                actions: [
                  for (final (label, icon) in const [
                    ('打开升级包', AppIcons.folderOpen),
                    ('重新下载升级包', AppIcons.download),
                    ('复制错误详情', AppIcons.copy),
                    ('安装并重启', AppIcons.refresh),
                  ])
                    AppButton(label, icon: icon, onPress: () {}),
                ],
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull, reason: '$width at $scale');
        return tester.getTopLeft(find.byType(AppButton).first).dx >
            tester.getTopRight(find.text('安装失败')).dx;
      }

      for (final scale in [1.0, 1.5, 2.0, 2.25]) {
        for (var width = 400.0; width <= 1300; width += 20) {
          await beside(width, scale);
        }
      }
      expect(await beside(1000, 1), isTrue);
      expect(await beside(1000, 2), isFalse);
      expect(await beside(1300, 2), isTrue);
    });

    testWidgets('a low window does not pin the stage', (tester) async {
      window(tester, const Size(844, 390));
      await tester.pumpWidget(galleryApp(phone: true));
      await settle(tester);
      final top = tester.getRect(find.byType(PreviewStage)).top;
      tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position
          .jumpTo(200);
      await settle(tester);
      expect(tester.getRect(find.byType(PreviewStage)).top, top - 200);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('columns share the grid and can end on one line', (
      tester,
    ) async {
      window(tester, const Size(1200, 900));
      Widget cards({required bool equal}) => SizedBox(
        width: 936,
        child: PageColumns(
          flex: const [7, 5],
          equal: equal,
          children: const [
            AppCard(children: [SizedBox(height: 300)]),
            AppCard(children: [NoticeBanner(title: '提示')]),
          ],
        ),
      );
      await show(tester, cards(equal: false));
      final short = tester.getSize(find.byType(AppCard).last).height;
      await show(tester, cards(equal: true));
      final sizes = [
        for (final card in find.byType(AppCard).evaluate()) card.size!,
      ];
      expect(sizes.first.width, closeTo(536, .1));
      expect(sizes.last.width, closeTo(376, .1));
      expect(sizes.last.height, sizes.first.height);
      expect(short, lessThan(sizes.last.height));
    });

    testWidgets('masonry keeps the order and evens out its columns', (
      tester,
    ) async {
      window(tester, const Size(1200, 900));
      Future<Rect Function(double)> lay(List<double> heights) async {
        await show(
          tester,
          SizedBox(
            width: 552,
            child: Masonry(
              children: [
                for (final height in heights)
                  SizedBox(key: ValueKey(height), height: height),
              ],
            ),
          ),
        );
        final origin = tester.getTopLeft(find.byType(Masonry));
        return (double height) =>
            tester.getRect(find.byKey(ValueKey(height))).shift(-origin);
      }

      var cell = await lay([100, 60, 40, 30]);
      // The gutter of a wide window is 24, as in the prototype.
      expect(cell(100), const Rect.fromLTWH(0, 0, 264, 100));
      expect(cell(60), const Rect.fromLTWH(288, 0, 264, 60));
      expect(cell(40), const Rect.fromLTWH(288, 84, 264, 40));
      expect(cell(30), const Rect.fromLTWH(288, 148, 264, 30));
      expect(tester.getSize(find.byType(Masonry)).height, 178);

      cell = await lay([50, 51, 52, 100]);
      expect(cell(51), const Rect.fromLTWH(0, 74, 264, 51));
      expect(cell(52), const Rect.fromLTWH(288, 0, 264, 52));
      expect(cell(100), const Rect.fromLTWH(288, 76, 264, 100));
      expect(tester.getSize(find.byType(Masonry)).height, 176);

      // With shortestFirst and gap 16: the first row reads left to right and
      // each further cell lands in the shortest column.
      await show(
        tester,
        const SizedBox(
          width: 936,
          child: Masonry(
            minColumnWidth: 280,
            maxColumns: 3,
            gap: AppSpace.s16,
            shortestFirst: true,
            children: [
              SizedBox(key: ValueKey('a'), height: 100),
              SizedBox(key: ValueKey('b'), height: 140),
              SizedBox(key: ValueKey('c'), height: 100),
              SizedBox(key: ValueKey('d'), height: 80),
              SizedBox(key: ValueKey('e'), height: 60),
            ],
          ),
        ),
      );
      final shelfOrigin = tester.getTopLeft(find.byType(Masonry));
      Rect shelfCell(String id) =>
          tester.getRect(find.byKey(ValueKey(id))).shift(-shelfOrigin);
      expect(shelfCell('a').left, closeTo(0, .01));
      expect(shelfCell('a').width, closeTo(301.33, .01));
      expect(shelfCell('b').left, closeTo(317.33, .01));
      expect(shelfCell('c').left, closeTo(634.67, .01));
      expect(shelfCell('d').left, closeTo(0, .01));
      expect(shelfCell('d').top, closeTo(116, .01));
      expect(shelfCell('e').left, closeTo(634.67, .01));
      expect(shelfCell('e').top, closeTo(116, .01));
      // Sums of fractions can end a little below the height of the one card.
      final uneven = [
        for (var height = 238.001; height < 239; height += .001)
          if (-24 + (height + 24) < height) height,
      ];
      expect(uneven, isNotEmpty);
      for (final height in uneven.take(3)) {
        cell = await lay([height]);
        expect(cell(height).height, moreOrLessEquals(height));
        expect(
          tester.getSize(find.byType(Masonry)).height,
          moreOrLessEquals(height),
        );
      }
    });
  });

  testWidgets('toasts: once, above the bar, and taps pass', (tester) async {
    window(tester, const Size(390, 844));
    var taps = 0;
    late BuildContext context;
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.ios,
        home: Column(
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => taps++,
                child: Builder(
                  builder: (inner) {
                    context = inner;
                    return const SizedBox.expand();
                  },
                ),
              ),
            ),
            const ToastDock(child: SizedBox(height: 100)),
          ],
        ),
      ),
    );
    showToast(context, '已保存');
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    showToast(context, '已保存');
    showToast(context, '已复制');
    await tester.pumpAndSettle();
    expect(find.text('已保存'), findsOneWidget);
    expect(tester.getBottomLeft(find.text('已复制')).dy, lessThan(844 - 100 - 12));
    await tester.tapAt(tester.getCenter(find.text('已保存')));
    expect(taps, 1);
    // The second call started the four seconds again.
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('已保存'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('已保存'), findsNothing);
  });

  testWidgets('a toast moves with the actions of a sheet', (tester) async {
    window(tester, const Size(390, 844));
    late BuildContext context;
    await show(
      tester,
      platform: BridgePlatform.android,
      Builder(
        builder: (inner) {
          context = inner;
          return const SizedBox();
        },
      ),
    );
    double toast() => tester.getRect(find.byKey(const ValueKey('已复制'))).bottom;
    showToast(context, '已复制');
    await tester.pumpAndSettle();
    expect(toast(), 844 - 16);
    final answer = confirm(context, title: '卸载？');
    await tester.pumpAndSettle();
    expect(toast(), lessThan(tester.getRect(find.byType(AppButton).first).top));
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pumpAndSettle();
    expect(toast(), lessThan(tester.getRect(find.byType(AppButton).first).top));
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await answer, isFalse);
    expect(toast(), 844 - 16);
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('a sheet never cuts the text of its actions', (tester) async {
    late BuildContext context;
    for (final (width, scale, labels) in const [
      (390.0, 1.0, ['取消', '添加']),
      (390.0, 1.0, ['关闭', '复制错误详情', '下载升级包']),
      (390.0, 1.0, ['关闭', '复制错误详情', '重新下载升级包', '打开升级包']),
      (430.0, 1.0, ['关闭', '复制错误详情', '重新下载升级包', '打开升级包']),
      (360.0, 1.0, ['关闭', '永久删除并卸载']),
      (320.0, 1.5, ['关闭', '复制错误详情', '重新下载升级包', '打开升级包']),
    ]) {
      final reason = '$labels at $width, text x $scale';
      window(tester, Size(width, 844));
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await show(
        tester,
        platform: BridgePlatform.android,
        Builder(
          builder: (inner) {
            context = inner;
            return const SizedBox();
          },
        ),
      );
      final closed = showAppDialog<void>(
        context,
        builder: (context) => DialogPane(
          title: '检查更新',
          actions: [
            for (final label in labels) AppButton(label, onPress: () {}),
          ],
          child: const SizedBox(),
        ),
      );
      await tester.pumpAndSettle();
      final lines = <double, List<Rect>>{};
      for (final label in labels) {
        final text = tester.renderObject<RenderBox>(find.text(label));
        expect(
          text.size.width,
          greaterThanOrEqualTo(
            text.getMaxIntrinsicWidth(double.infinity) - .01,
          ),
          reason: '$label of $reason',
        );
        final button = tester.getRect(find.widgetWithText(AppButton, label));
        (lines[button.top] ??= []).add(button);
      }
      // Every line is filled, in the order of the actions.
      for (final line in lines.values) {
        // The margin, border and padding of the sheet.
        expect(line.first.left, closeTo(8 + 1 + 16, .01), reason: reason);
        expect(line.last.right, closeTo(width - 25, .01), reason: reason);
        for (final (index, button) in line.indexed.skip(1)) {
          expect(
            button.left - line[index - 1].right,
            closeTo(AppSpace.s8, .01),
            reason: reason,
          );
        }
      }
      if (labels.length == 2 && width == 390) {
        expect(lines.values.single.first.width, lines.values.single.last.width);
      }
      Navigator.pop(context);
      await tester.pumpAndSettle();
      await closed;
    }
  });

  testWidgets('a sheet that may not be left comes back from a drag', (
    tester,
  ) async {
    window(tester, const Size(390, 844));
    var free = true, stays = 0;
    late StateSetter change;
    await show(
      tester,
      platform: BridgePlatform.android,
      Builder(
        builder: (context) => AppButton(
          '打开',
          onPress: () => showAppDialog<void>(
            context,
            builder: (context) => StatefulBuilder(
              builder: (context, setState) {
                change = setState;
                return PopScope(
                  canPop: free,
                  onPopInvokedWithResult: (left, _) => left ? null : stays++,
                  child: DialogPane(
                    title: '表单',
                    child: SizedBox(height: 400, child: Text('正文 $free')),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    final title = find.text('表单');
    Future<void> open() async {
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
    }

    Future<void> dragAll() async {
      final top = tester.getTopLeft(title);
      final body = tester.getCenter(find.textContaining('正文'));
      // The handle, the title and the content.
      for (final from in [Offset(195, top.dy - 16), top, body]) {
        await tester.flingFrom(from, const Offset(0, 420), 2000);
        await tester.pumpAndSettle();
        await tester.timedDragFrom(
          from,
          const Offset(0, 600),
          const Duration(seconds: 1),
        );
        await tester.pumpAndSettle();
      }
    }

    await open();
    // It may become so while it is open.
    change(() => free = false);
    await tester.pumpAndSettle();
    final place = tester.getRect(title);
    await dragAll();
    expect(title, findsOneWidget);
    expect(tester.getRect(title), place);
    // Every way out asks the page.
    expect(stays, 6);
    stays = 0;
    await tester.tapAt(const Offset(195, 40));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(stays, 2);
    expect(title, findsOneWidget);

    change(() => free = true);
    await tester.pumpAndSettle();
    await tester.fling(title, const Offset(0, 420), 2000);
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a long menu stays out of the bars of the system', (
    tester,
  ) async {
    window(tester, const Size(390, 844));
    tester.view
      ..padding = const FakeViewPadding(top: 59, bottom: 34)
      ..viewPadding = const FakeViewPadding(top: 59, bottom: 34);
    for (final (top, count) in const [(560.0, 30), (560.0, 11), (90.0, 30)]) {
      await show(
        tester,
        platform: BridgePlatform.ios,
        // The page has taken the padding already, as every page does.
        SafeArea(
          key: UniqueKey(),
          child: Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: EdgeInsets.only(top: top - 59),
              child: AppMenuButton(
                label: '更多',
                groups: [
                  [
                    for (var i = 0; i < count; i++)
                      MenuEntry('第 $i 项', onPress: () {}),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.bySemanticsLabel('更多'));
      await tester.pumpAndSettle();
      final menu = tester.getRect(find.byType(FItemGroup));
      final reason = '$count entries below a button at $top: $menu';
      expect(menu.top, greaterThanOrEqualTo(59 + 8), reason: reason);
      expect(menu.bottom, lessThanOrEqualTo(844 - 34 - 8), reason: reason);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('a text button opens a menu, and a long press is no tooltip', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final picked = <String>[];
    final groups = [
      [
        MenuEntry('排序', onPress: () => picked.add('排序')),
        const MenuEntry('隐藏', subtitle: '正在使用', onPress: null),
      ],
    ];
    await show(
      tester,
      platform: BridgePlatform.android,
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppMenu(
            groups: groups,
            trigger:
                (
                  context, {
                  required open,
                  required toggle,
                  required focusNode,
                }) => AppButton(
                  '管理',
                  expanded: open,
                  focusNode: focusNode,
                  onPress: toggle,
                ),
          ),
          AppMenuButton(label: '更多', groups: groups),
        ],
      ),
    );
    final button = find.bySemanticsLabel('管理');
    expect(
      tester.getSemantics(button),
      isSemantics(hasExpandedState: true, isExpanded: false, isButton: true),
    );
    await tab(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.getSemantics(button), isSemantics(isExpanded: true));
    expect(
      tester.getSemantics(find.bySemanticsLabel('隐藏，正在使用')),
      isSemantics(isEnabled: false),
    );
    expect(find.text('正在使用'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked, ['排序']);

    // The finger stays down for a while: it is still a press on the menu.
    final finger = await tester.startGesture(
      tester.getCenter(find.bySemanticsLabel('更多')),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('更多'), findsNothing);
    await finger.up();
    await tester.pumpAndSettle();
    expect(find.text('排序'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    handle.dispose();
  });

  // Flutter 3.50 looks for the place of a control outside the view, on a page
  // that the barrier of a dialog hides from screen readers, and crashes.
  final toggles = <String, Widget Function(bool on)>{
    'icon button': (on) =>
        AppIconButton(AppIcons.dots, label: '操作', onPress: on ? () {} : null),
    'toggled button': (on) => AppIconButton(
      AppIcons.lock,
      label: '固定',
      toggled: true,
      onPress: on ? () {} : null,
    ),
    'menu button': (on) => AppIconButton(
      AppIcons.dots,
      label: '更多',
      expanded: false,
      onPress: on ? () {} : null,
    ),
    'switch': (on) =>
        AppSwitch(label: '开关', value: true, onChanged: on ? (_) {} : null),
    'checkbox': (on) =>
        AppCheckbox(label: '勾选', value: true, onChanged: on ? (_) {} : null),
    'filter': (on) => AppFilterChip(
      label: '筛选',
      selected: true,
      onChanged: on ? (_) {} : null,
    ),
  };
  for (final MapEntry(key: name, value: control) in toggles.entries) {
    testWidgets('a page may change below a dialog: $name', (tester) async {
      window(tester, const Size(420, 860));
      final free = ValueNotifier(true);
      addTearDown(free.dispose);
      late BuildContext page;
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.android,
          home: ValueListenableBuilder(
            valueListenable: free,
            builder: (context, on, _) {
              page = context;
              return PageScaffold(
                title: '页面',
                children: [
                  if (!on) const Text('忙'),
                  Masonry(
                    children: [
                      for (var i = 0; i < 12; i++)
                        AppCard(
                          children: [
                            const SizedBox(height: 120),
                            Row(
                              children: [
                                const Spacer(),
                                name == 'checkbox'
                                    ? Expanded(child: control(on))
                                    : control(on),
                              ],
                            ),
                          ],
                        ),
                    ],
                  ),
                ],
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      free.value = false;
      await tester.pump();
      showAppDialog<void>(
        page,
        builder: (_) => const DialogPane(title: '问题', child: Text('文字')),
      );
      await tester.pumpAndSettle(const Duration(milliseconds: 100));
      for (var change = 0; change < 3; change++) {
        free.value = !free.value;
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      }
    });
  }

  testWidgets('a long press for the tooltip has the name of its button', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await show(
      tester,
      AppIconButton(AppIcons.trash, label: '删除', onPress: () {}),
      platform: BridgePlatform.android,
    );
    expect(
      tester.getSemantics(find.byType(AppIconButton)),
      isSemantics(label: '删除', hasTapAction: true, hasLongPressAction: true),
    );
    await tester.longPress(find.byType(AppIconButton));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('删除'), findsOneWidget);
    expect(find.bySemanticsLabel('删除'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    handle.dispose();
  });

  testWidgets('a text field tells about another text only', (tester) async {
    final text = TextEditingController(text: '一');
    addTearDown(text.dispose);
    final told = <String>[];
    await show(
      tester,
      AppSearchField(
        label: '搜索',
        controller: text,
        clearButton: true,
        onChanged: told.add,
      ),
    );
    await tester.tap(find.byType(EditableText));
    text.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    expect(told, isEmpty);
    await tester.enterText(find.byType(EditableText), '一二');
    await tester.pump();
    expect(told, ['一二']);
    await tester.tap(find.bySemanticsLabel('清除搜索'));
    await tester.pumpAndSettle();
    expect(told, ['一二', '']);
  });

  testWidgets('a text field for codes, and one as high as its parent', (
    tester,
  ) async {
    final text = TextEditingController(text: '行\n' * 40);
    addTearDown(text.dispose);
    await show(
      tester,
      SizedBox(
        height: 200,
        child: AppTextField(
          label: '编码',
          hideLabel: true,
          controller: text,
          autocorrect: false,
          expands: true,
        ),
      ),
    );
    expect(tester.getSize(find.byType(FTextField)).height, 200);
    final field = tester.widget<EditableText>(find.byType(EditableText));
    expect((field.autocorrect, field.enableSuggestions), (false, false));
  });

  testWidgets('a checkbox can stand between on and off', (tester) async {
    final handle = tester.ensureSemantics();
    final changes = <bool>[];
    await show(
      tester,
      AppCheckbox(
        label: '全部',
        value: false,
        mixed: true,
        onChanged: changes.add,
      ),
    );
    expect(
      tester.getSemantics(find.bySemanticsLabel('全部')),
      isSemantics(hasCheckedState: true, isCheckStateMixed: true),
    );
    expect(find.byIcon(AppIcons.minus), findsOneWidget);
    await tester.tap(find.text('全部'));
    await tester.pumpAndSettle();
    expect(changes, [true]);
    handle.dispose();
  });

  testWidgets('a card keeps its name with a title of its own', (tester) async {
    final handle = tester.ensureSemantics();
    await show(
      tester,
      const AppCard(
        title: '键道6',
        titleWidget: Row(children: [Text('键道'), StatusBadge('正在使用')]),
      ),
    );
    expect(
      tester.getSemantics(find.bySemanticsLabel('键道6')),
      isSemantics(label: '键道6', isHeader: true),
    );
    final name = tester.widget<RichText>(
      find.descendant(of: find.text('键道'), matching: find.byType(RichText)),
    );
    expect(name.text.style!.fontSize, AppType.title.fontSize);
    handle.dispose();
  });

  testWidgets('a dialog opened from a menu keeps the focus', (tester) async {
    bool? answer;
    await show(
      tester,
      Builder(
        builder: (context) => AppMenuButton(
          label: '更多',
          groups: [
            [MenuEntry('更新', onPress: () {})],
            [
              MenuEntry(
                '卸载',
                danger: true,
                onPress: () async => answer = await confirm(
                  context,
                  title: '卸载？',
                  text: '文件会被删除。',
                  ok: '确定卸载',
                  danger: true,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    await tab(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('确定卸载'), findsOneWidget);
    // Goes to 取消, not to the button behind the dialog.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(answer, isFalse);
    expect(find.text('更新'), findsNothing);
    // The tooltip timer of the trigger.
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('confirm: only the ok button says yes', (tester) async {
    late BuildContext context;
    await show(
      tester,
      Builder(
        builder: (inner) {
          context = inner;
          return const SizedBox();
        },
      ),
    );
    Future<bool> ask() =>
        confirm(context, title: '卸载？', text: '文件会被删除。', ok: '卸载', danger: true);

    var answer = ask();
    await tester.pumpAndSettle();
    await tester.tap(find.text('卸载'));
    await tester.pumpAndSettle();
    expect(await answer, isTrue);

    // A dangerous question starts on 取消.
    answer = ask();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(await answer, isFalse);

    answer = ask();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(await answer, isFalse);
  });

  testWidgets('equal columns re-measure when a column grows and shrinks', (
    tester,
  ) async {
    window(tester, const Size(1200, 900));
    var extra = 0.0;
    late StateSetter change;
    final text = TextEditingController();
    addTearDown(text.dispose);
    await show(
      tester,
      SizedBox(
        width: 936,
        child: SingleChildScrollView(
          child: PageColumns(
            flex: const [7, 5],
            equal: true,
            children: [
              StatefulBuilder(
                builder: (context, setState) {
                  change = setState;
                  return AppCard(children: [SizedBox(height: 120 + extra)]);
                },
              ),
              LayoutBuilder(
                builder: (context, constraints) => AppCard(
                  children: [
                    SizedBox(
                      height: constraints.hasBoundedHeight
                          ? constraints.maxHeight - AppSpace.s32 - 2
                          : 80,
                      child: AppTextField(
                        label: '试打',
                        hideLabel: true,
                        expands: true,
                        controller: text,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    List<double> heights() => [
      for (final card in find.byType(AppCard).evaluate()) card.size!.height,
    ];
    final initial = heights();
    expect(initial.last, closeTo(initial.first, .02));
    expect(
      tester.getSize(find.byType(AppTextField)).height,
      closeTo(initial.first - AppSpace.s32 - 2, .02),
    );

    change(() => extra = 140);
    await tester.pump();
    expect(tester.takeException(), isNull);
    final grown = heights();
    expect(grown.first, closeTo(initial.first + 140, .02));
    expect(grown.last, closeTo(grown.first, .02));
    expect(
      tester.getSize(find.byType(AppTextField)).height,
      closeTo(grown.first - AppSpace.s32 - 2, .02),
    );

    change(() => extra = 0);
    await tester.pump();
    expect(tester.takeException(), isNull);
    final shrunk = heights();
    expect(shrunk.first, closeTo(initial.first, .02));
    expect(shrunk.last, closeTo(shrunk.first, .02));
  });

  testWidgets('multiline placeholder sits at top edge and disabled is clear', (
    tester,
  ) async {
    for (final (platform, expectedSingleTop) in const [
      (BridgePlatform.macOs, 6.0),
      (BridgePlatform.ios, 10.0),
      (BridgePlatform.android, 10.0),
    ]) {
      final single = TextEditingController();
      final multi = TextEditingController();
      final disabled = TextEditingController();
      addTearDown(single.dispose);
      addTearDown(multi.dispose);
      addTearDown(disabled.dispose);
      await show(
        tester,
        platform: platform,
        SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpace.s12,
            children: [
              AppTextField(
                label: '单行',
                hideLabel: true,
                placeholder: '单行提示',
                controller: single,
              ),
              AppTextField(
                label: '多行',
                hideLabel: true,
                lines: 2,
                placeholder: '多行提示',
                controller: multi,
              ),
              AppTextField(
                label: '禁用',
                hideLabel: true,
                lines: 2,
                placeholder: '禁用提示',
                enabled: false,
                clearWhenDisabled: true,
                controller: disabled,
              ),
            ],
          ),
        ),
      );
      final singleBox = tester.getRect(find.byType(FTextField).at(0));
      final singleHint = tester.getRect(find.text('单行提示'));
      expect(
        singleHint.top - singleBox.top,
        closeTo(expectedSingleTop, .5),
        reason: 'single-line on $platform',
      );
      final multiBox = tester.getRect(find.byType(FTextField).at(1));
      final multiHint = tester.getRect(find.text('多行提示'));
      expect(multiBox.height, 80, reason: 'multiline min height on $platform');
      expect(
        multiHint.top - multiBox.top,
        closeTo(AppSpace.s8 + 1, .5),
        reason: 'multiline on $platform',
      );
      final disabledDec = tester
          .widget<TextField>(find.byType(TextField).at(2))
          .decoration!;
      expect(disabledDec.fillColor, const Color(0x00000000));
      final disabledBox = tester.widget<DecoratedBox>(
        find
            .ancestor(
              of: find.byType(FTextField).at(2),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      final appDec = disabledBox.decoration as AppDecoration;
      expect(
        appDec.border,
        AppPalette.of(tester.element(find.byType(TextField).at(2))).line,
      );
      expect(
        appDec.radius,
        platform == BridgePlatform.macOs ? AppRadius.sm : AppRadius.md,
      );
    }
  });

  testWidgets('android preview stage keeps content height with play button', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    var played = 0;
    Future<({Rect stage, Rect dots, Rect icon, Rect button})> measure(
      BridgePlatform platform,
    ) async {
      await show(
        tester,
        platform: platform,
        SizedBox(
          width: 358,
          child: PreviewStage.keyboard(
            label: '边输边译',
            controls: [
              AppIconButton(
                AppIcons.playerPlay,
                label: '播放下一步',
                onPress: () => played++,
              ),
            ],
            child: const SizedBox(width: 390, height: 268),
          ),
        ),
      );
      return (
        stage: tester.getRect(find.byType(PreviewStage)),
        dots: tester.getRect(
          find.byWidgetPredicate(
            (w) => w is CustomPaint && w.painter is StageDots,
          ),
        ),
        icon: tester.getRect(find.byIcon(AppIcons.playerPlay)),
        button: tester.getRect(find.byType(AppIconButton)),
      );
    }

    final ios = await measure(BridgePlatform.ios);
    final android = await measure(BridgePlatform.android);
    expect(android.button.size, const Size(44, 44));
    expect(
      tester.getSemantics(find.bySemanticsLabel('播放下一步')).rect.size,
      const Size(44, 44),
    );
    await tester.tapAt(android.button.topRight + const Offset(-.5, .5));
    await tester.pump(const Duration(milliseconds: 300));
    expect(played, 1);
    expect(android.dots.top - android.stage.top, ios.dots.top - ios.stage.top);
    expect(android.dots.height, ios.dots.height);
    expect(android.dots.height, 242);
    expect(
      android.icon.topLeft - android.stage.topLeft,
      ios.icon.topLeft - ios.stage.topLeft,
    );
    handle.dispose();
  });

  testWidgets('non-sticky preview stage uses page muted colour in both modes', (
    tester,
  ) async {
    for (final (scheme, expected) in const [
      (UiColorSchemeDto.light, Color(0xFF4C5469)),
      (UiColorSchemeDto.dark, Color(0xFFA5AFC8)),
    ]) {
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          scheme: scheme,
          home: AmbientGround(
            child: Center(
              child: SizedBox(
                width: 536,
                child: PreviewStage.candidate(
                  label: '云端联想与续写',
                  controls: [
                    AppIconButton(
                      AppIcons.playerPlay,
                      label: '播放下一步',
                      onPress: () {},
                    ),
                  ],
                  child: const SizedBox(width: 200, height: 80),
                ),
              ),
            ),
          ),
        ),
      );
      expect(tester.widget<Text>(find.text('云端联想与续写')).style!.color, expected);
      expect(
        tester.widget<Icon>(find.byIcon(AppIcons.playerPlay)).color,
        expected,
      );
    }
  });

  testWidgets('dialog pane supports optional subtitle and close button', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    // Desktop dialog: subtitle 4 px below title, close button top right.
    window(tester, const Size(1200, 820));
    var closed = 0;
    late BuildContext host;
    await show(
      tester,
      Builder(
        builder: (context) {
          host = context;
          return const SizedBox();
        },
      ),
    );
    var open = showAppDialog<void>(
      host,
      large: true,
      builder: (context) => DialogPane(
        title: 'KeyTao AI 订阅',
        subtitle: '查看当前计划、剩余额度与升级选项。',
        onClose: () {
          closed++;
          Navigator.pop(context);
        },
        child: const Text('正文'),
      ),
    );
    await tester.pumpAndSettle();
    final dialog = tester.getRect(find.byType(DialogPane));
    final title = tester.getRect(find.text('KeyTao AI 订阅'));
    final subtitle = tester.getRect(find.text('查看当前计划、剩余额度与升级选项。'));
    final closeBtn = tester.getRect(find.byType(AppIconButton));
    expect(subtitle.top - title.bottom, closeTo(AppSpace.s4, .5));
    expect(closeBtn.top - dialog.top, closeTo(20, .5));
    expect(dialog.right - closeBtn.right, closeTo(18, .5));
    final closeSemantics = find.descendant(
      of: find.byType(DialogPane),
      matching: find.bySemanticsLabel('关闭'),
    );
    expect(
      tester.getSemantics(closeSemantics),
      isSemantics(label: '关闭', isButton: true, hasTapAction: true),
    );
    await tester.tap(closeSemantics);
    await tester.pumpAndSettle();
    await open;
    expect(closed, 1);

    // Escape still closes the dialog as today.
    open = showAppDialog<void>(
      host,
      builder: (context) => DialogPane(
        title: '标题',
        onClose: () => Navigator.pop(context),
        child: const Text('正文'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await open;
    expect(find.byType(DialogPane), findsNothing);

    // Android sheet: 44 px layout, touch target and semantics, matching iOS.
    window(tester, const Size(390, 844));
    await show(
      tester,
      platform: BridgePlatform.android,
      Builder(
        builder: (context) {
          host = context;
          return const SizedBox();
        },
      ),
    );
    var sheetClosed = 0;
    open = showAppDialog<void>(
      host,
      builder: (context) => DialogPane(
        title: 'KeyTao AI 订阅',
        subtitle: '查看当前计划、剩余额度与升级选项。',
        onClose: () {
          sheetClosed++;
          Navigator.pop(context);
        },
        child: const Text('正文'),
      ),
    );
    await tester.pumpAndSettle();
    final sheet = tester.getRect(find.byType(DialogPane));
    final sheetTitle = tester.getRect(find.text('KeyTao AI 订阅'));
    final sheetSubtitle = tester.getRect(find.text('查看当前计划、剩余额度与升级选项。'));
    final sheetClose = tester.getRect(find.byType(AppIconButton));
    final sheetIcon = tester.getRect(find.byIcon(AppIcons.x));
    expect(sheetSubtitle.top - sheetTitle.bottom, closeTo(AppSpace.s4, .5));
    expect(sheetClose.size, const Size(44, 44));
    expect(
      tester.getSemantics(find.bySemanticsLabel('关闭')).rect.size,
      const Size(44, 44),
    );
    expect(sheetIcon.top - sheet.top, closeTo(26, .5));
    expect(sheet.right - sheetIcon.right, closeTo(16, .5));
    await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
    await tester.tapAt(sheetClose.topRight + const Offset(-.5, .5));
    await tester.pumpAndSettle();
    await open;
    expect(sheetClosed, 1);
    handle.dispose();
  });

  testWidgets('AppDecoration paints inset 1 px ring inside border', (
    tester,
  ) async {
    const ring = Color(0xFF3B73D9);
    const border = Color(0xFF3B73D9);
    const a = AppDecoration(
      color: Color(0xFFFFFFFF),
      border: border,
      insetRing: ring,
      radius: AppRadius.md,
    );
    const b = AppDecoration(
      color: Color(0xFFFFFFFF),
      border: border,
      radius: AppRadius.md,
    );
    expect(a, isNot(b));
    expect(a.padding, const EdgeInsets.all(1));
    expect(a.lerpTo(b, .5)?.insetRing, Color.lerp(ring, null, .5));

    await show(
      tester,
      const SizedBox(
        width: 120,
        height: 80,
        child: DecoratedBox(decoration: a),
      ),
    );
    final box = find.byWidgetPredicate(
      (w) => w is DecoratedBox && w.decoration == a,
    );
    final outer = RRect.fromRectAndRadius(
      const Rect.fromLTWH(0, 0, 120, 80),
      const Radius.circular(AppRadius.md),
    );
    final inner = outer.deflate(1);
    final ringInner = inner.deflate(1);
    expect(
      box,
      paints
        ..drrect(outer: inner, inner: ringInner, color: ring)
        ..drrect(outer: outer, inner: inner, color: border),
    );
  });

  test('new AppIcons glyphs use Tabler code points', () {
    expect(AppIcons.playerStop.codePoint, 0xed4a);
    expect(AppIcons.gift.codePoint, 0xeb68);
    expect(AppIcons.receipt.codePoint, 0xedfd);
    expect(AppIcons.buildingStore.codePoint, 0xea4e);
    expect(AppIcons.cloudOff.codePoint, 0xed3e);
    expect(AppIcons.devices.codePoint, 0xeb87);
    for (final icon in const [
      AppIcons.playerStop,
      AppIcons.gift,
      AppIcons.receipt,
      AppIcons.buildingStore,
      AppIcons.cloudOff,
      AppIcons.devices,
    ]) {
      expect(icon.fontFamily, 'KeyTaoIcons');
    }
  });

  testWidgets('disabled fields keep field fill by default', (tester) async {
    final single = TextEditingController();
    final search = TextEditingController();
    final batch = TextEditingController();
    addTearDown(single.dispose);
    addTearDown(search.dispose);
    addTearDown(batch.dispose);
    await show(
      tester,
      SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpace.s8,
          children: [
            AppTextField(label: '用户名', controller: single, enabled: false),
            AppSearchField(
              label: '搜索词语或编码',
              controller: search,
              enabled: false,
            ),
            AppTextField(
              label: 'Rime 词库文本',
              controller: batch,
              lines: 5,
              enabled: false,
            ),
          ],
        ),
      ),
    );
    final palette = AppPalette.of(tester.element(find.byType(TextField).first));
    for (var i = 0; i < 3; i++) {
      final field = tester.widget<TextField>(find.byType(TextField).at(i));
      expect(
        field.decoration!.fillColor,
        palette.fieldFill,
        reason: 'disabled field $i keeps fieldFill',
      );
    }
  });

  testWidgets(
    'android preview stage keeps prototype gaps for every control mix',
    (tester) async {
      final cases = <String, List<Widget> Function()>{
        'button + segmented': () => [
          AppButton('主键', iconEnd: AppIcons.chevronDown, onPress: () {}),
          Segmented<bool>(
            label: '语言',
            options: const {false: '中文', true: '英文'},
            value: false,
            onChanged: (_) {},
          ),
        ],
        'button + select': () => [
          AppButton('主键', onPress: () {}),
          AppSelect<int>(
            label: '分类',
            options: const {0: '常规'},
            value: 0,
            onChanged: (_) {},
          ),
        ],
        'icon + icon': () => [
          AppIconButton(AppIcons.moon, label: '深色', onPress: () {}),
          AppIconButton(AppIcons.book, label: '助记', onPress: () {}),
        ],
        'icon + segmented': () => [
          AppIconButton(AppIcons.playerPlay, label: '试按', onPress: () {}),
          Segmented<bool>(
            label: '语言',
            options: const {false: '中文', true: '英文'},
            value: false,
            onChanged: (_) {},
          ),
        ],
        'theme editor (icon + select)': () => [
          AppIconButton(AppIcons.playerPlay, label: '试按', onPress: () {}),
          AppSelect<int>(
            label: '分类',
            options: const {0: '背景与外观'},
            value: 0,
            onChanged: (_) {},
          ),
        ],
        'keyboard editor (button + segmented + menu)': () => [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 112),
            child: AppButton(
              '主键',
              iconEnd: AppIcons.chevronDown,
              onPress: () {},
            ),
          ),
          Segmented<bool>(
            label: '语言',
            options: const {false: '中文', true: '英文'},
            value: false,
            onChanged: (_) {},
          ),
          AppMenuButton(
            icon: AppIcons.adjustmentsHorizontal,
            label: '预览选项',
            groups: [
              [MenuEntry('深色', onPress: () {})],
            ],
          ),
        ],
        'skin switched (select)': () => [
          AppSelect<int>(
            label: '预览内容',
            options: const {0: '候选框'},
            value: 0,
            onChanged: (_) {},
          ),
        ],
      };

      for (final MapEntry(key: name, value: buildControls) in cases.entries) {
        Future<({Rect stage, Rect dots, List<Rect> controls})> measure(
          BridgePlatform platform,
        ) async {
          final controls = buildControls();
          await show(
            tester,
            platform: platform,
            SizedBox(
              width: 358,
              child: PreviewStage.keyboard(
                label: '实时预览',
                controls: controls,
                child: const SizedBox(width: 390, height: 268),
              ),
            ),
          );
          return (
            stage: tester.getRect(find.byType(PreviewStage)),
            dots: tester.getRect(
              find.byWidgetPredicate(
                (w) => w is CustomPaint && w.painter is StageDots,
              ),
            ),
            controls: [
              for (final control in controls)
                tester.getRect(find.byWidget(control)),
            ],
          );
        }

        final ios = await measure(BridgePlatform.ios);
        final android = await measure(BridgePlatform.android);
        expect(android.dots.height, 242, reason: '$name dots height');
        expect(
          android.dots.top - android.stage.top,
          ios.dots.top - ios.stage.top,
          reason: '$name dots top',
        );
        // Last control sits 4 px inside the 1 px stage border.
        expect(
          (android.stage.right - 1) - android.controls.last.right,
          closeTo(AppSpace.s4, .1),
          reason: '$name right margin',
        );
        for (var i = 0; i < android.controls.length; i++) {
          expect(
            android.controls[i].left - android.stage.left,
            closeTo(ios.controls[i].left - ios.stage.left, .1),
            reason: '$name control $i left matches iOS',
          );
          if (i > 0) {
            expect(
              android.controls[i].left - android.controls[i - 1].right,
              closeTo(AppSpace.s4, .1),
              reason: '$name gap ${i - 1}->$i',
            );
          }
        }
      }
    },
  );

  testWidgets(
    'dialog pane scrolls subtitle and never overflows at 320x568 scale 2.0',
    (tester) async {
      const longTitle = '一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十一'; // 31 chars
      const longSubtitle =
          '甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲乙丙丁戊己庚辛壬癸甲'; // 51 chars
      for (final platform in const [
        BridgePlatform.android,
        BridgePlatform.ios,
        BridgePlatform.macOs,
      ]) {
        window(tester, const Size(320, 568));
        tester.platformDispatcher.textScaleFactorTestValue = 2.0;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        late BuildContext host;
        await show(
          tester,
          platform: platform,
          Builder(
            builder: (context) {
              host = context;
              return const SizedBox();
            },
          ),
        );
        final open = showAppDialog<void>(
          host,
          large: true,
          builder: (context) => DialogPane(
            title: longTitle,
            subtitle: longSubtitle,
            onClose: () => Navigator.pop(context),
            actions: [
              AppButton('查看我的订单', onPress: () {}),
              AppButton('前往网页升级与管理', rank: ButtonRank.primary, onPress: () {}),
            ],
            child: const SizedBox(height: 200, child: Text('正文内容')),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.takeException(),
          isNull,
          reason: 'no overflow on $platform',
        );
        expect(
          find.ancestor(
            of: find.text(longSubtitle),
            matching: find.byType(SingleChildScrollView),
          ),
          findsOneWidget,
          reason: 'subtitle scrolls with body on $platform',
        );
        final before = tester.getTopLeft(find.text(longSubtitle)).dy;
        tester
            .state<ScrollableState>(
              find.descendant(
                of: find.byType(DialogPane),
                matching: find.byType(Scrollable),
              ),
            )
            .position
            .jumpTo(80);
        await tester.pump();
        expect(
          tester.getTopLeft(find.text(longSubtitle)).dy,
          lessThan(before - 50),
          reason: 'subtitle scrolls away on $platform',
        );
        Navigator.pop(host);
        await tester.pumpAndSettle();
        await open;
      }
    },
  );

  testWidgets('dialog pane close button respects PopScope like Escape', (
    tester,
  ) async {
    window(tester, const Size(1200, 820));
    var canLeave = false;
    var asked = 0;
    var closed = 0;
    late StateSetter change;
    late BuildContext host;
    await show(
      tester,
      Builder(
        builder: (context) {
          host = context;
          return const SizedBox();
        },
      ),
    );
    final open = showAppDialog<void>(
      host,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) {
          change = setState;
          return PopScope(
            canPop: canLeave,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) asked++;
            },
            child: DialogPane(
              title: '编辑',
              onClose: () {
                closed++;
                Navigator.pop(context);
              },
              child: const Text('正文'),
            ),
          );
        },
      ),
    );
    await tester.pumpAndSettle();
    final closeButton = find.descendant(
      of: find.byType(DialogPane),
      matching: find.byType(AppIconButton),
    );
    await tester.tap(closeButton);
    await tester.pumpAndSettle();
    expect(asked, 1);
    expect(closed, 0);
    expect(find.byType(DialogPane), findsOneWidget);

    change(() => canLeave = true);
    await tester.pump();
    await tester.tap(closeButton);
    await tester.pumpAndSettle();
    await open;
    expect(closed, 1);
    expect(find.byType(DialogPane), findsNothing);
  });

  testWidgets(
    'Android button touch slop does not shift headers, cards, banners or sheets',
    (tester) async {
      Future<
        ({
          double sectionHeight,
          Rect sectionTitle,
          Rect sectionIcon,
          double bannerHeight,
          Rect bannerBtn,
          double cardHeight,
          Rect cardIcon,
          Rect cardBtn1,
          Rect cardBtn2,
          Rect cardActionIcon,
          double sheetHeight,
          Rect sheetBtn,
        })
      >
      measure(BridgePlatform platform) async {
        window(tester, const Size(390, 844));
        late BuildContext host;
        await show(
          tester,
          platform: platform,
          SizedBox(
            width: 358,
            child: SingleChildScrollView(
              child: Builder(
                builder: (context) {
                  host = context;
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: AppSpace.s16,
                    children: [
                      PageSection(
                        title: '语音输入',
                        trailing: [
                          AppIconButton(
                            AppIcons.refresh,
                            key: const ValueKey('sec-refresh'),
                            label: '刷新语音',
                            onPress: () {},
                          ),
                        ],
                        children: [
                          NoticeBanner(
                            tone: Tone.warning,
                            title: '请选择识别引擎。',
                            actions: [
                              AppButton(
                                '选择语音引擎',
                                key: const ValueKey('banner-btn'),
                                onPress: () {},
                              ),
                            ],
                          ),
                        ],
                      ),
                      AppCard(
                        title: '输入法状态',
                        trailing: [
                          AppIconButton(
                            AppIcons.refresh,
                            key: const ValueKey('card-refresh'),
                            label: '刷新状态',
                            onPress: () {},
                          ),
                        ],
                        actions: [
                          AppButton(
                            '打开系统设置',
                            key: const ValueKey('card-btn-1'),
                            onPress: () {},
                          ),
                          AppButton(
                            '切换键盘',
                            key: const ValueKey('card-btn-2'),
                            onPress: () {},
                          ),
                          AppIconButton(
                            AppIcons.refresh,
                            key: const ValueKey('card-action-icon'),
                            label: '重新检查',
                            onPress: () {},
                          ),
                        ],
                        children: const [SizedBox(height: 60)],
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
        final section = tester.getRect(find.byType(PageSection));
        final banner = tester.getRect(find.byType(NoticeBanner));
        final card = tester.getRect(find.byType(AppCard));
        final sectionTitle = tester
            .getRect(find.text('语音输入'))
            .shift(-section.topLeft);
        final sectionIcon = tester
            .getRect(
              find.descendant(
                of: find.byKey(const ValueKey('sec-refresh')),
                matching: find.byType(Icon),
              ),
            )
            .shift(-section.topLeft);
        final bannerBtn = tester
            .getRect(find.byKey(const ValueKey('banner-btn')))
            .shift(-banner.topLeft);
        final cardIcon = tester
            .getRect(
              find.descendant(
                of: find.byKey(const ValueKey('card-refresh')),
                matching: find.byType(Icon),
              ),
            )
            .shift(-card.topLeft);
        final cardBtn1 = tester
            .getRect(find.byKey(const ValueKey('card-btn-1')))
            .shift(-card.topLeft);
        final cardBtn2 = tester
            .getRect(find.byKey(const ValueKey('card-btn-2')))
            .shift(-card.topLeft);
        final cardActionIcon = tester
            .getRect(
              find.descendant(
                of: find.byKey(const ValueKey('card-action-icon')),
                matching: find.byType(Icon),
              ),
            )
            .shift(-card.topLeft);

        final open = showAppDialog<void>(
          host,
          builder: (context) => DialogPane(
            title: '选择语音引擎',
            actions: [
              AppButton(
                '取消',
                key: const ValueKey('sheet-cancel'),
                onPress: () => Navigator.pop(context),
              ),
            ],
            child: const Text('引擎列表'),
          ),
        );
        await tester.pumpAndSettle();
        final sheet = tester.getRect(find.byType(DialogPane));
        final sheetBtn = tester
            .getRect(find.byKey(const ValueKey('sheet-cancel')))
            .shift(-sheet.topLeft);
        Navigator.pop(host);
        await tester.pumpAndSettle();
        await open;

        return (
          sectionHeight: section.height,
          sectionTitle: sectionTitle,
          sectionIcon: sectionIcon,
          bannerHeight: banner.height,
          bannerBtn: bannerBtn,
          cardHeight: card.height,
          cardIcon: cardIcon,
          cardBtn1: cardBtn1,
          cardBtn2: cardBtn2,
          cardActionIcon: cardActionIcon,
          sheetHeight: sheet.height,
          sheetBtn: sheetBtn,
        );
      }

      final ios = await measure(BridgePlatform.ios);
      final android = await measure(BridgePlatform.android);
      expect(android.sectionHeight, closeTo(ios.sectionHeight, .1));
      expect(android.sectionTitle.top, closeTo(ios.sectionTitle.top, .1));
      expect(android.sectionIcon.left, closeTo(ios.sectionIcon.left, .1));
      expect(android.sectionIcon.top, closeTo(ios.sectionIcon.top, .1));
      expect(android.bannerHeight, closeTo(ios.bannerHeight, .1));
      expect(android.bannerBtn.top, closeTo(ios.bannerBtn.top, .1));
      expect(android.cardHeight, closeTo(ios.cardHeight, .1));
      expect(android.cardIcon.left, closeTo(ios.cardIcon.left, .1));
      expect(android.cardIcon.top, closeTo(ios.cardIcon.top, .1));
      expect(android.cardBtn1.top, closeTo(ios.cardBtn1.top, .1));
      expect(
        android.cardBtn2.left - android.cardBtn1.right,
        closeTo(AppSpace.s8, .1),
      );
      expect(android.cardActionIcon.left, closeTo(ios.cardActionIcon.left, .1));
      expect(android.cardActionIcon.top, closeTo(ios.cardActionIcon.top, .1));
      expect(android.sheetHeight, closeTo(ios.sheetHeight, .1));
      expect(android.sheetBtn.top, closeTo(ios.sheetBtn.top, .1));

      // Scale 2.0 on Android: wrapped ActionBar and sheet actions have no overlap and no negative space.
      window(tester, const Size(390, 844));
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await show(
        tester,
        platform: BridgePlatform.android,
        SizedBox(
          width: 358,
          child: AppCard(
            title: '较长的标题在两倍字号下换行显示',
            trailing: [
              AppIconButton(AppIcons.refresh, label: '刷新', onPress: () {}),
              AppIconButton(AppIcons.dots, label: '更多', onPress: () {}),
            ],
            actions: [
              AppButton('主要操作按钮', key: const ValueKey('s2-a'), onPress: () {}),
              AppButton('次要操作按钮', key: const ValueKey('s2-b'), onPress: () {}),
            ],
            children: const [SizedBox(height: 20)],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final a = tester.getRect(find.byKey(const ValueKey('s2-a')));
      final b = tester.getRect(find.byKey(const ValueKey('s2-b')));
      expect(a.overlaps(b), isFalse);

      // Trailing ActionBar in AppCard.children matches AppCard.actions on Android.
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await show(
        tester,
        platform: BridgePlatform.android,
        SizedBox(
          width: 358,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: AppCard(
                  key: const ValueKey('card-actions'),
                  actions: [
                    AppButton(
                      '确定',
                      key: const ValueKey('card-actions-btn'),
                      onPress: () {},
                    ),
                  ],
                  children: const [SizedBox(height: 20)],
                ),
              ),
              Expanded(
                child: AppCard(
                  key: const ValueKey('card-child-bar'),
                  children: [
                    const SizedBox(height: 20),
                    ActionBar(
                      children: [
                        AppButton(
                          '确定',
                          key: const ValueKey('card-child-bar-btn'),
                          onPress: () {},
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('card-child-bar'))).height,
        closeTo(
          tester.getRect(find.byKey(const ValueKey('card-actions'))).height,
          .1,
        ),
      );
      expect(
        tester.getRect(find.byKey(const ValueKey('card-child-bar-btn'))).top,
        closeTo(
          tester.getRect(find.byKey(const ValueKey('card-actions-btn'))).top,
          .1,
        ),
      );
    },
  );

  testWidgets('ghost busy AppIconButton keeps mutedControl ink', (
    tester,
  ) async {
    await show(
      tester,
      const AppIconButton(
        AppIcons.refresh,
        label: '重新检查',
        rank: ButtonRank.ghost,
        busy: true,
        onPress: null,
      ),
    );
    final spinner = tester.widget<Spinner>(find.byType(Spinner));
    final palette = AppPalette.of(tester.element(find.byType(AppIconButton)));
    expect(spinner.color, palette.mutedControl);
  });

  testWidgets(
    'SettingTile.stacked uses 12 px vertical padding with description on touch',
    (tester) async {
      window(tester, const Size(390, 844));
      for (final platform in [BridgePlatform.ios, BridgePlatform.android]) {
        await show(
          tester,
          platform: platform,
          SizedBox(
            width: 358,
            child: SettingTile.stacked(
              label: '英文模式',
              description: '提示说明',
              below: Segmented<String>(
                label: '英文模式',
                full: true,
                options: const {'ascii': 'ASCII', 'schema': '英文方案'},
                value: 'ascii',
                onChanged: (_) {},
              ),
            ),
          ),
        );
        // 12 top + 24 label + 16 desc + 8 gap + 44 segmented + 12 bottom = 116.
        expect(
          tester.getSize(find.byType(SettingTile)).height,
          116,
          reason: 'stacked height with description on $platform',
        );
      }

      // SegmentedTile forwards per-option disabled set and uses 116 px stacked height.
      final picked = <String>[];
      await show(
        tester,
        platform: BridgePlatform.android,
        SizedBox(
          width: 358,
          child: SegmentedTile<String>(
            label: '英文模式',
            description: '提示说明',
            options: const {'ascii': 'ASCII', 'schema': '英文方案'},
            value: 'ascii',
            disabled: const {'schema'},
            onChanged: picked.add,
          ),
        ),
      );
      expect(tester.getSize(find.byType(SegmentedTile<String>)).height, 116);
      await tester.tap(find.text('英文方案').last, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(picked, isEmpty);
    },
  );

  group('Android 44 px touch targets without probing', () {
    testWidgets(
      'nothing outside drawn controls reacts, lists scroll flush below buttons, and tooltips meet 44x44',
      (tester) async {
        final handle = tester.ensureSemantics();
        window(tester, const Size(390, 844));

        // Finding 1: two buttons 2 px apart — tapping in the 2 px gap hits neither.
        var a = 0, b = 0;
        await show(
          tester,
          platform: BridgePlatform.android,
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 2,
            children: [
              AppIconButton(
                AppIcons.plus,
                key: const ValueKey('gap-a'),
                label: '甲',
                onPress: () => a++,
              ),
              AppIconButton(
                AppIcons.minus,
                key: const ValueKey('gap-b'),
                label: '乙',
                onPress: () => b++,
              ),
            ],
          ),
        );
        final ra = tester.getRect(find.byKey(const ValueKey('gap-a')));
        final rb = tester.getRect(find.byKey(const ValueKey('gap-b')));
        await tester.tapAt(Offset(rb.left - 0.5, rb.center.dy));
        await tester.tapAt(Offset(ra.right + 0.5, ra.center.dy));
        expect((a, b), (0, 0));

        // Finding 2: control behind a covering surface does not react to taps inside the cover.
        var behind = 0;
        await show(
          tester,
          platform: BridgePlatform.android,
          SizedBox(
            width: 200,
            height: 120,
            child: Stack(
              children: [
                Positioned(
                  left: 20,
                  top: 40,
                  child: AppButton(
                    '后面',
                    key: const ValueKey('covered-btn'),
                    onPress: () => behind++,
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: 52,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: const SizedBox.expand(),
                  ),
                ),
              ],
            ),
          ),
        );
        final covered = tester.getRect(find.byKey(const ValueKey('covered-btn')));
        await tester.tapAt(Offset(covered.center.dx, covered.top + 11));
        expect(behind, 0);

        // Finding 3: a ListView flush below a button scrolls from 1.5 px inside its top.
        var btnTaps = 0;
        final scroller = ScrollController();
        addTearDown(scroller.dispose);
        await show(
          tester,
          platform: BridgePlatform.android,
          SizedBox(
            width: 358,
            height: 240,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppButton(
                  '上方按钮',
                  key: const ValueKey('above-list'),
                  onPress: () => btnTaps++,
                ),
                Expanded(
                  child: ListView(
                    controller: scroller,
                    children: const [SizedBox(height: 600)],
                  ),
                ),
              ],
            ),
          ),
        );
        final above = tester.getRect(find.byKey(const ValueKey('above-list')));
        await tester.dragFrom(
          Offset(above.center.dx, above.bottom + 1.5),
          const Offset(0, -100),
        );
        await tester.pumpAndSettle();
        expect(scroller.offset, greaterThan(40));
        expect(btnTaps, 0);

        // Findings 4 & 5: FTooltip around AppButton and tightly clipped AppIconButton meet 44x44.
        await show(
          tester,
          platform: BridgePlatform.android,
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: AppSpace.s8,
            children: [
              FTooltip(
                tipBuilder: (context, _) => const Text('在 GitHub 点 Star'),
                child: AppButton(
                  'Star',
                  icon: AppIcons.star,
                  onPress: () {},
                ),
              ),
              ClipRect(
                child: SizedBox.square(
                  dimension: 44,
                  child: AppIconButton(
                    AppIcons.refresh,
                    label: '裁剪刷新',
                    onPress: () {},
                  ),
                ),
              ),
            ],
          ),
        );
        await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
        expect(
          tester.getSemantics(find.byType(AppButton)).rect.height,
          greaterThanOrEqualTo(44),
        );
        handle.dispose();
      },
    );

    testWidgets(
      'Round 2 geometry scenarios and PreviewStage.controlSpacing match iOS on Android',
      (tester) async {
        Future<
          ({
            double barHeight,
            double bannerHeight,
            double bannerXTop,
            double logHeaderHeight,
            double logIconGap,
            double wrappedChipTop,
            double wrappedBarHeight,
            double tabletDialogHeight,
            double tabletBtnTop,
            double stageGap8,
          })
        >
        measure(BridgePlatform platform) async {
          window(tester, const Size(390, 844));
          await show(
            tester,
            platform: platform,
            SizedBox(
              width: 358,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s8,
                  children: [
                    ActionBar(
                      key: const ValueKey('standalone-bar'),
                      children: [AppButton('检查更新', onPress: () {})],
                    ),
                    NoticeBanner(
                      key: const ValueKey('dismiss-banner'),
                      title: '一句话提示',
                      onDismiss: () {},
                    ),
                    SectionHeader(
                      key: const ValueKey('log-header'),
                      title: '运行日志',
                      minHeight: 44,
                      trailing: [
                        Transform.translate(
                          offset: const Offset(4, 0),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AppIconButton(
                                AppIcons.refresh,
                                key: const ValueKey('log-a'),
                                label: '刷新',
                                onPress: () {},
                              ),
                              AppIconButton(
                                AppIcons.trash,
                                key: const ValueKey('log-b'),
                                label: '清空',
                                onPress: () {},
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    SizedBox(
                      width: 358,
                      child: ActionBar(
                        key: const ValueKey('dict-filters'),
                        children: [
                          AppSelect<String>(
                            label: '来源',
                            options: const {'a': 'keytao.cizu.extended'},
                            value: 'a',
                            onChanged: (_) {},
                          ),
                          AppFilterChip(
                            label: '仅重码',
                            selected: false,
                            onChanged: (_) {},
                          ),
                          AppFilterChip(
                            key: const ValueKey('dict-chip'),
                            label: '仅已修改',
                            selected: false,
                            onChanged: (_) {},
                          ),
                        ],
                      ),
                    ),
                    PreviewStage.keyboard(
                      label: '实时预览',
                      controlSpacing: AppSpace.s8,
                      controls: [
                        AppButton(
                          '主键盘',
                          key: const ValueKey('stage-layer'),
                          onPress: () {},
                        ),
                        Segmented<bool>(
                          key: const ValueKey('stage-lang'),
                          label: '语言',
                          options: const {false: '中文', true: '英文'},
                          value: false,
                          onChanged: (_) {},
                        ),
                      ],
                      child: const SizedBox(width: 390, height: 268),
                    ),
                  ],
                ),
              ),
            ),
          );
          final barHeight = tester
              .getSize(find.byKey(const ValueKey('standalone-bar')))
              .height;
          final banner = tester.getRect(
            find.byKey(const ValueKey('dismiss-banner')),
          );
          final bannerXTop = tester.getRect(find.byIcon(AppIcons.x)).top - banner.top;
          final logHeaderHeight = tester
              .getSize(find.byKey(const ValueKey('log-header')))
              .height;
          final logIconGap =
              tester.getRect(find.byKey(const ValueKey('log-b'))).left -
              tester.getRect(find.byKey(const ValueKey('log-a'))).left;
          final dictBar = tester.getRect(
            find.byKey(const ValueKey('dict-filters')),
          );
          final wrappedChipTop =
              tester.getRect(find.byKey(const ValueKey('dict-chip'))).top -
              dictBar.top;
          final stageGap8 =
              tester.getRect(find.byKey(const ValueKey('stage-lang'))).left -
              tester.getRect(find.byKey(const ValueKey('stage-layer'))).right;

          // Tablet 900 DialogPane with Row(actions) as in account_pane.dart:56.
          window(tester, const Size(900, 700));
          late BuildContext host;
          await show(
            tester,
            platform: platform,
            Builder(
              builder: (context) {
                host = context;
                return const SizedBox();
              },
            ),
          );
          final open = showAppDialog<void>(
            host,
            builder: (context) => DialogPane(
              title: '我的',
              actions: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    AppButton(
                      '退出登录',
                      key: const ValueKey('tab-logout'),
                      rank: ButtonRank.danger,
                      onPress: () {},
                    ),
                    AppButton('关闭', onPress: () => Navigator.pop(context)),
                  ],
                ),
              ],
              child: const SizedBox(height: 60),
            ),
          );
          await tester.pumpAndSettle();
          final dialog = tester.getRect(find.byType(DialogPane));
          final btnTop =
              tester.getRect(find.byKey(const ValueKey('tab-logout'))).top -
              dialog.top;
          Navigator.pop(host);
          await tester.pumpAndSettle();
          await open;

          return (
            barHeight: barHeight,
            bannerHeight: banner.height,
            bannerXTop: bannerXTop,
            logHeaderHeight: logHeaderHeight,
            logIconGap: logIconGap,
            wrappedChipTop: wrappedChipTop,
            wrappedBarHeight: dictBar.height,
            tabletDialogHeight: dialog.height,
            tabletBtnTop: btnTop,
            stageGap8: stageGap8,
          );
        }

        final ios = await measure(BridgePlatform.ios);
        final android = await measure(BridgePlatform.android);
        expect(android.barHeight, ios.barHeight);
        expect(android.barHeight, 44);
        expect(android.bannerHeight, ios.bannerHeight);
        expect(android.bannerHeight, 46);
        expect(android.bannerXTop, ios.bannerXTop);
        expect(android.logHeaderHeight, ios.logHeaderHeight);
        expect(android.logHeaderHeight, 44);
        expect(android.logIconGap, ios.logIconGap);
        expect(android.logIconGap, 44);
        expect(android.wrappedChipTop, ios.wrappedChipTop);
        expect(android.wrappedChipTop, 56);
        expect(android.wrappedBarHeight, ios.wrappedBarHeight);
        expect(android.wrappedBarHeight, 104);
        expect(android.tabletDialogHeight, ios.tabletDialogHeight);
        expect(android.tabletBtnTop, ios.tabletBtnTop);
        expect(android.stageGap8, ios.stageGap8);
        expect(android.stageGap8, 8);
      },
    );
  });

  group('wave 3 shared components', () {
    testWidgets(
      'full-page phone dialogs use translucent floatFill and stacked dialogs turn the lower one opaque',
      (tester) async {
        // Phone full-page dialog uses 90% translucent floatFill + BackdropFilter.
        window(tester, const Size(390, 844));
        late BuildContext phoneHost;
        await show(
          tester,
          platform: BridgePlatform.ios,
          Builder(
            builder: (context) {
              phoneHost = context;
              return const SizedBox();
            },
          ),
        );
        final full = showAppDialog<void>(
          phoneHost,
          fullPage: true,
          builder: (context) => const DialogPane(
            title: '全屏弹层',
            child: Text('内容'),
          ),
        );
        await tester.pumpAndSettle();
        final lightPalette = AppPalette.of(phoneHost).onGlass;
        final sheetBox = tester.widget<ColoredBox>(
          find
              .descendant(
                of: find.byType(FloatingSurface),
                matching: find.byType(ColoredBox),
              )
              .first,
        );
        expect(sheetBox.color, lightPalette.floatFill);
        expect(
          find.descendant(
            of: find.byType(FloatingSurface),
            matching: find.byType(BackdropFilter),
          ),
          findsOneWidget,
        );
        Navigator.pop(phoneHost);
        await tester.pumpAndSettle();
        await full;

        // Desktop stacked dialogs: lower dialog becomes opaque while top stays translucent.
        window(tester, const Size(1200, 800));
        late BuildContext deskHost;
        await show(
          tester,
          platform: BridgePlatform.macOs,
          Builder(
            builder: (context) {
              deskHost = context;
              return const SizedBox();
            },
          ),
        );
        final first = showAppDialog<void>(
          deskHost,
          builder: (context) => const DialogPane(
            title: '底层弹层',
            child: Text('底层'),
          ),
        );
        await tester.pumpAndSettle();
        Color surfaceColor(int index) {
          final surface = find.byType(FloatingSurface).at(index);
          final container = tester.widget<Container>(
            find
                .descendant(
                  of: surface,
                  matching: find.byType(Container),
                )
                .first,
          );
          return (container.decoration! as AppDecoration).color!;
        }

        expect(surfaceColor(0), lightPalette.floatFill);
        final second = showAppDialog<void>(
          deskHost,
          builder: (context) => const DialogPane(
            title: '顶层弹层',
            child: Text('顶层'),
          ),
        );
        await tester.pumpAndSettle();
        expect(surfaceColor(0), lightPalette.opaque.floatFill);
        expect(surfaceColor(1), lightPalette.floatFill);
        Navigator.pop(deskHost);
        await tester.pumpAndSettle();
        await second;
        expect(surfaceColor(0), lightPalette.floatFill);
        Navigator.pop(deskHost);
        await tester.pumpAndSettle();
        await first;
      },
    );

    testWidgets(
      'AppMenu fits the exact 8 px viewport margin without extra popover padding',
      (tester) async {
        window(tester, const Size(390, 844));
        await show(
          tester,
          platform: BridgePlatform.ios,
          Stack(
            children: [
              Positioned(
                left: 206,
                top: 6,
                child: AppMenuButton(
                  label: '更多',
                  groups: [
                    [
                      MenuEntry('复制副本', onPress: () {}),
                      MenuEntry('导出 JSON', onPress: () {}),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
        await tester.tap(find.bySemanticsLabel('更多'));
        await tester.pumpAndSettle();
        final menuBox = tester.getRect(find.text('复制副本'));
        // Menu stays aligned to button left (x=206) instead of flipping left to 74.
        expect(menuBox.left, greaterThan(200));
      },
    );

    testWidgets(
      'disabled MenuEntry exposes tooltip and screen reader label on desktop',
      (tester) async {
        window(tester, const Size(1200, 800));
        final semantics = tester.ensureSemantics();
        await show(
          tester,
          platform: BridgePlatform.macOs,
          Center(
            child: AppMenuButton(
              label: '操作',
              groups: [
                [
                  const MenuEntry(
                    '删除',
                    tooltip: '当前正在使用，无法删除',
                    onPress: null,
                  ),
                ],
              ],
            ),
          ),
        );
        await tester.tap(find.bySemanticsLabel('操作'));
        await tester.pumpAndSettle();
        expect(find.bySemanticsLabel('删除，当前正在使用，无法删除'), findsOneWidget);
        final pointer = await tester.createGesture(
          kind: ui.PointerDeviceKind.mouse,
        );
        await pointer.addPointer(location: Offset.zero);
        await pointer.moveTo(tester.getCenter(find.text('删除')));
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(find.text('当前正在使用，无法删除'), findsOneWidget);
        await pointer.removePointer();
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        semantics.dispose();
      },
    );

    testWidgets(
      'disabled fields, trailing heights, try-out overrides and default AppSearchField match prototype',
      (tester) async {
        final ctrl = TextEditingController(text: '搜索词');
        final pwd = TextEditingController();
        addTearDown(ctrl.dispose);
        addTearDown(pwd.dispose);

        for (final (platform, expectedTrailingHeight) in const [
          (BridgePlatform.macOs, 34.0),
          (BridgePlatform.ios, 46.0),
        ]) {
          await show(
            tester,
            platform: platform,
            SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: AppSpace.s8,
                children: [
                  AppTextField(
                    key: const ValueKey('disabled-plain'),
                    label: '禁用输入',
                    hideLabel: true,
                    enabled: false,
                    controller: ctrl,
                  ),
                  AppTextField(
                    key: const ValueKey('trailing-field'),
                    label: '密码',
                    hideLabel: true,
                    controller: pwd,
                    trailing: AppIconButton(
                      AppIcons.eye,
                      label: '显示密码',
                      onPress: () {},
                    ),
                  ),
                  Builder(
                    builder: (context) => AppTextField(
                      key: const ValueKey('tryout-field'),
                      label: '试打',
                      hideLabel: true,
                      controller: pwd,
                      radius: AppRadius.lg,
                      fill: AppPalette.of(context).surfaceFill,
                    ),
                  ),
                  AppSelect<String>(
                    key: const ValueKey('disabled-select'),
                    label: '词典',
                    options: const {'a': '默认'},
                    value: 'a',
                    onChanged: null,
                  ),
                  AppSearchField(
                    key: const ValueKey('default-search'),
                    label: '搜索设置',
                    controller: ctrl,
                  ),
                ],
              ),
            ),
          );
          await tester.pumpAndSettle();
          final palette = AppPalette.of(
            tester.element(find.byKey(const ValueKey('disabled-plain'))),
          );
          // Disabled AppTextField keeps controlBorder unless clearWhenDisabled.
          final disabledField = tester.widget<TextField>(
            find.descendant(
              of: find.byKey(const ValueKey('disabled-plain')),
              matching: find.byType(TextField),
            ),
          );
          final disabledBorder =
              (disabledField.decoration!.border! as WidgetStateInputBorder)
                  .resolve({WidgetState.disabled});
          expect(disabledBorder.borderSide.color, palette.controlBorder);

          // Field with trailing icon button is 34 on desktop and 46 on phones.
          expect(
            tester.getRect(find.byKey(const ValueKey('trailing-field'))).height,
            expectedTrailingHeight,
          );

          // Try-out overrides radius and fill.
          final tryoutField = tester.widget<TextField>(
            find.descendant(
              of: find.byKey(const ValueKey('tryout-field')),
              matching: find.byType(TextField),
            ),
          );
          expect(tryoutField.decoration!.fillColor, palette.surfaceFill);
          final tryoutBorder =
              (tryoutField.decoration!.border! as WidgetStateInputBorder)
                  .resolve(const <WidgetState>{});
          expect(
            (tryoutBorder as OutlineInputBorder).borderRadius,
            BorderRadius.circular(AppRadius.lg),
          );

          // Disabled AppSelect chevron stays mutedControl.
          final chevron = tester.widget<Icon>(
            find.descendant(
              of: find.byKey(const ValueKey('disabled-select')),
              matching: find.byType(Icon),
            ),
          );
          expect(chevron.color, palette.mutedControl);

          // Default AppSearchField has no clear X button.
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('default-search')),
              matching: find.bySemanticsLabel('清除搜索'),
            ),
            findsNothing,
          );
        }
      },
    );

    testWidgets(
      'one-line desktop NoticeBanner aligns title at top 13 and AppProgress supports compact gap',
      (tester) async {
        window(tester, const Size(1200, 800));
        await show(
          tester,
          platform: BridgePlatform.macOs,
          SizedBox(
            width: 600,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: AppSpace.s16,
              children: [
                NoticeBanner(
                  tone: Tone.error,
                  title: '保存候选工具栏失败',
                  onDismiss: () {},
                ),
                const AppProgress(
                  key: ValueKey('compact-progress'),
                  label: '正在下载…',
                  value: .4,
                  gap: AppSpace.s4,
                ),
              ],
            ),
          ),
        );
        final banner = tester.getRect(find.byType(NoticeBanner));
        final title = tester.getRect(find.text('保存候选工具栏失败'));
        expect(banner.height, 50);
        // 1 px border + 12 px top padding = 13 px from top edge.
        expect(title.top - banner.top, closeTo(13, .5));

        final label = tester.getRect(find.text('正在下载…'));
        final bar = tester.getRect(
          find.descendant(
            of: find.byKey(const ValueKey('compact-progress')),
            matching: find.byType(SizedBox),
          ),
        );
        expect(bar.top - label.bottom, closeTo(AppSpace.s4, .5));
      },
    );

    testWidgets(
      'SettingTile switch row gives a long description room up to 268 px without touching the switch',
      (tester) async {
        window(tester, const Size(390, 844));
        const desc = '收起键盘下方的系统底部留白，适合已隐藏导航条或辅助栏时使用。';
        await show(
          tester,
          platform: BridgePlatform.android,
          SizedBox(
            width: 358,
            child: SettingGroup(
              children: [
                SettingTile(
                  label: '零底栏模式',
                  description: desc,
                  control: AppSwitch(
                    label: '零底栏模式',
                    value: false,
                    onChanged: (_) {},
                  ),
                ),
              ],
            ),
          ),
        );
        final textBox = tester.getRect(find.text(desc));
        final toggleBox = tester.getRect(find.byType(AppSwitch));
        expect(textBox.width, greaterThanOrEqualTo(264));
        expect(textBox.right, lessThanOrEqualTo(toggleBox.left - 4));
      },
    );

    testWidgets(
      'PageScaffold banner-to-stage gap respects gap 16 and PreviewStage.candidate centres waiting block by default',
      (tester) async {
        window(tester, const Size(390, 844));
        await show(
          tester,
          platform: BridgePlatform.ios,
          PageScaffold(
            title: '编辑',
            gap: AppSpace.s16,
            banner: const SizedBox(key: ValueKey('top-bar'), height: 44),
            sticky: const PreviewStage.keyboard(
              key: ValueKey('stage'),
              child: SizedBox(width: 200, height: 100),
            ),
            children: const [SizedBox(key: ValueKey('body'), height: 100)],
          ),
        );
        final bar = tester.getRect(find.byKey(const ValueKey('top-bar')));
        final stage = tester.getRect(find.byKey(const ValueKey('stage')));
        final body = tester.getRect(find.byKey(const ValueKey('body')));
        expect(stage.top - bar.bottom, closeTo(AppSpace.s16, .5));
        expect(body.top - stage.bottom, closeTo(AppSpace.s16, .5));

        window(tester, const Size(1200, 800));
        await show(
          tester,
          platform: BridgePlatform.macOs,
          const SizedBox(
            width: 500,
            child: PreviewStage.candidate(
              key: ValueKey('centered-wait'),
              loading: true,
              child: null,
            ),
          ),
        );
        final stageBox = tester.getRect(
          find.byKey(const ValueKey('centered-wait')),
        );
        final blocks = tester.widgetList<Container>(
          find.descendant(
            of: find.byKey(const ValueKey('centered-wait')),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Container &&
                  w.constraints?.maxWidth == 48 &&
                  w.constraints?.maxHeight == 32,
            ),
          ),
        );
        expect(blocks.length, 6);
        final topBlock = tester.getRect(
          find
              .descendant(
                of: find.byKey(const ValueKey('centered-wait')),
                matching: find.byWidgetPredicate(
                  (w) =>
                      w is Container &&
                      w.constraints?.maxWidth == 48 &&
                      w.constraints?.maxHeight == 32,
                ),
              )
              .first,
        );
        expect(topBlock.center.dx, closeTo(stageBox.center.dx, .5));
      },
    );
  });
}
