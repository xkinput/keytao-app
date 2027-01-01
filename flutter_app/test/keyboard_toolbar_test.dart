import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/ui/app_icons.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/toolbar_buttons.dart';
import 'package:keytao/src/ui/mobile_keyboard_preview.dart'
    show toolbarActionIconFor;
import 'package:keytao/src/ui/shell_frame.dart';

import 'keyboard_fixture.dart';

const _defaults = [
  'rime',
  'language',
  'ai',
  'editor',
  'clipboard',
  'emoji',
  'layout',
];

Future<KeyboardController> _open(
  WidgetTester tester, {
  Size size = const Size(700, 1100),
  List<ToolbarButton>? saved,
}) async {
  final c = KeyboardController();
  if (saved != null) c.mobileToolbarButtons = saved;
  await openApp(tester, c, size, page: AppPage.settings);
  await press(tester, byKey('settings-page-工具栏、剪贴板与语音'));
  await press(tester, byKey('settings-toolbar-editor-button'));
  expect(byKey('mobile-toolbar-editor-page'), findsOneWidget);
  return c;
}

Future<void> _save(WidgetTester tester) =>
    press(tester, byKey('toolbar-save-button'));

List<Object?> _ids(KeyboardController c) => [
  for (final button in c.toolbars.last) button['id'],
];

/// The default buttons from the top to the bottom.
List<String> _shown(WidgetTester tester) {
  double top(String id) => tester.getTopLeft(byKey('toolbar-item-$id')).dy;
  return [..._defaults]..sort((a, b) => top(a).compareTo(top(b)));
}

void main() {
  testWidgets('buttons are added and saved for every keyboard', (tester) async {
    final c = await _open(tester);
    expect(
      tester.widget<AppButton>(byKey('toolbar-save-button')).onPress,
      isNull,
    );
    await press(tester, byKey('toolbar-preset-undo'));
    expect(byKey('toolbar-item-ai'), findsOneWidget);
    expect(byKey('toolbar-item-undo'), findsOneWidget);
    expect(
      find.descendant(
        of: byKey('mobile-toolbar-live-preview'),
        matching: find.byIcon(AppIcons.arrowBackUp),
      ),
      findsOneWidget,
    );
    // Once is enough.
    expect(
      tester.widget<AppButton>(byKey('toolbar-preset-undo')).onPress,
      isNull,
    );
    await press(tester, byKey('toolbar-add-custom'));
    await tester.enterText(byKey('toolbar-label-input-custom_1'), '贴');
    await tester.pumpAndSettle();
    await press(tester, byKey('toolbar-toggle-emoji'));
    await _save(tester);
    expect(_ids(c), [..._defaults, 'undo', 'custom_1']);
    expect(c.toolbars.last.last, {
      'id': 'custom_1',
      'label': '贴',
      'action': {'type': 'edit', 'value': 'paste'},
      'enabled': true,
    });
    expect(c.toolbars.last[5], {'id': 'emoji', 'enabled': false});
    expect(c.takePendingToast(), '已保存候选工具栏（对所有键盘生效）');
    expect(c.saved, isEmpty);
    expect(tester.takeException(), isNull);
  });

  test('every action has the icon and the name of the phone keyboards', () {
    final rows = jsonDecode(
      File('../crates/keytao-theme/fixtures/toolbar_icons.json')
          .readAsStringSync(),
    ) as List;
    final known = <String>{};
    for (final row in rows.cast<List<dynamic>>()) {
      final [type as String, value as String?, glyph, name] = row;
      known.add('$type $value');
      final shown = toolbarActionIconFor(type, value);
      expect(
        shown?.icon.codePoint.toRadixString(16),
        glyph,
        reason: '$type $value',
      );
      expect(shown?.label, name, reason: '$type $value');
    }
    // Whatever can be chosen in the editor is in the table, or types text.
    for (final type in toolbarChoices.types.keys) {
      final Iterable<String?> targets = switch (type) {
        'edit' => toolbarChoices.verbs.keys,
        'panel' => toolbarChoices.panels.keys,
        'keyboardMode' => toolbarChoices.layers.keys,
        'mode' || 'input' || 'directInput' || 'rimeInput' => const <String>[],
        'openPage' => const ['add-word'],
        _ => const [null],
      };
      for (final value in targets) {
        expect(known, contains('$type $value'));
      }
    }
    expect(toolbarActionIconFor('mode', null)?.icon, AppIcons.language);
  });

  test('only the words of the user replace an icon', () {
    ToolbarButton button(String label, [String verb = 'lineStart']) => {
      'id': 'x',
      'label': label,
      'action': {'type': 'edit', 'value': verb},
    };
    for (final saved in ['', '行首', '快捷1']) {
      expect(toolbarIcon(button(saved)), AppIcons.arrowBarToLeft);
      expect(toolbarName(button(saved)), '行首');
    }
    expect(toolbarIcon(button('句首')), AppIcons.typography);
    expect(toolbarName(button('句首')), '句首');
    expect(toolbarIcon({'id': 'phrases'}), AppIcons.message);
  });

  testWidgets('another action drops the name KeyTao saved, not own words', (
    tester,
  ) async {
    const start = {'type': 'edit', 'value': 'lineStart'};
    final c = await _open(
      tester,
      size: const Size(700, 2400),
      saved: [
        {'id': 'old', 'label': '行首', 'action': start, 'enabled': true},
        {'id': 'own', 'label': '句首', 'action': start, 'enabled': true},
      ],
    );
    for (final id in ['old', 'own']) {
      await press(tester, byKey('toolbar-edit-$id'));
      await press(tester, byKey('toolbar-action-$id-target'));
      await pressText(tester, '移至行尾');
    }
    await _save(tester);
    const end = {'type': 'edit', 'value': 'lineEnd'};
    expect(c.toolbars.last, [
      {'id': 'old', 'action': end, 'enabled': true},
      {'id': 'own', 'label': '句首', 'action': end, 'enabled': true},
    ]);
    expect(toolbarIcon(c.toolbars.last.first), AppIcons.arrowBarToRight);
  });

  testWidgets('加词 is not there at first and can be added with its icon', (
    tester,
  ) async {
    final c = await _open(tester);
    expect(byKey('toolbar-item-add_word'), findsNothing);
    final inPreview = find.descendant(
      of: byKey('mobile-toolbar-live-preview'),
      matching: find.byIcon(AppIcons.textPlus),
    );
    expect(inPreview, findsNothing);
    await press(tester, byKey('toolbar-preset-add_word'));
    expect(inPreview, findsOneWidget);
    await press(tester, byKey('toolbar-add-custom'));
    await _save(tester);
    expect(c.toolbars.last.reversed.take(2), [
      {
        'id': 'custom_1',
        'action': {'type': 'edit', 'value': 'paste'},
        'enabled': true,
      },
      {
        'id': 'add_word',
        'action': {'type': 'openPage', 'value': 'add-word'},
        'enabled': true,
      },
    ]);
  });

  testWidgets('a phone adds buttons in a dialog', (tester) async {
    final c = await _open(tester, size: const Size(390, 844));
    expect(byKey('toolbar-preset-undo'), findsNothing);
    await press(tester, byKey('toolbar-add'));
    await press(tester, byKey('toolbar-preset-undo'));
    await press(tester, byKey('toolbar-preset-redo'));
    await pressText(tester, '完成');
    await _save(tester);
    expect(_ids(c), [..._defaults, 'undo', 'redo']);
  });

  testWidgets('the order changes by dragging, by keys and by buttons', (
    tester,
  ) async {
    final c = await _open(tester);
    final grip = byKey('toolbar-grip-rime');
    await tester.ensureVisible(grip);
    await tester.pumpAndSettle();
    final step =
        tester.getCenter(byKey('toolbar-grip-ai')).dy -
        tester.getCenter(byKey('toolbar-grip-language')).dy;
    final drag = await tester.startGesture(tester.getCenter(grip));
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 10; i++) {
      await drag.moveBy(Offset(0, step * 2 / 10));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await drag.up();
    await tester.pumpAndSettle();
    expect(_shown(tester).take(3), ['language', 'ai', 'rime']);
    // The page below shows the toolbar and changes with it.
    await _save(tester);
    expect(_ids(c).take(3), ['language', 'ai', 'rime']);

    // The focus goes with the button, so the key can be pressed again.
    final node = tester
        .widget<AppIconButton>(byKey('toolbar-grip-rime'))
        .focusNode!;
    node.requestFocus();
    await tester.pumpAndSettle();
    for (final (key, index) in [
      (LogicalKeyboardKey.arrowUp, 1),
      (LogicalKeyboardKey.arrowUp, 0),
      (LogicalKeyboardKey.arrowUp, 0),
      (LogicalKeyboardKey.arrowDown, 1),
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
      expect(node.hasFocus, isTrue);
      expect(
        tester.widget<AppIconButton>(byKey('toolbar-grip-rime')).label,
        '调整顺序：方案菜单 (Rime)，第 ${index + 1} 个，共 7 个',
      );
    }

    await press(tester, byKey('toolbar-edit-rime'));
    await press(tester, byKey('toolbar-down-rime'));
    await press(tester, byKey('toolbar-down-rime'));
    await press(tester, byKey('toolbar-up-rime'));
    await _save(tester);
    expect(_ids(c), [
      'language',
      'ai',
      'rime',
      'editor',
      'clipboard',
      'emoji',
      'layout',
    ]);
  });

  testWidgets('buttons are removed and the default comes back', (tester) async {
    final c = await _open(tester);
    expect(
      tester.widget<AppButton>(byKey('toolbar-reset-default')).onPress,
      isNull,
    );
    await press(tester, byKey('toolbar-edit-emoji'));
    await press(tester, byKey('toolbar-delete-emoji'));
    expect(find.text('移除「表情 Emoji」？'), findsOneWidget);
    await pressText(tester, '取消');
    expect(byKey('toolbar-item-emoji'), findsOneWidget);
    await press(tester, byKey('toolbar-delete-emoji'));
    await pressText(tester, '移除');
    expect(byKey('toolbar-item-emoji'), findsNothing);
    // What was removed can be added again.
    expect(byKey('toolbar-preset-emoji'), findsOneWidget);

    await press(tester, byKey('toolbar-reset-default'));
    await pressText(tester, '取消');
    expect(byKey('toolbar-item-emoji'), findsNothing);
    await press(tester, byKey('toolbar-reset-default'));
    await pressText(tester, '恢复默认');
    expect(byKey('toolbar-item-emoji'), findsOneWidget);
    await _save(tester);
    // The core keeps the default as an empty list.
    expect(c.toolbars.single, isEmpty);
    expect(c.takePendingToast(), '已恢复默认候选工具栏（对所有键盘生效）');
  });

  testWidgets('unsaved work is not lost', (tester) async {
    final c = await _open(tester);
    await press(tester, byKey('toolbar-preset-undo'));
    c.failure = '磁盘已满';
    await _save(tester);
    expect(find.widgetWithText(NoticeBanner, '磁盘已满'), findsOneWidget);

    await press(tester, button('返回'));
    expect(find.text('「候选工具栏」有未保存的修改。'), findsOneWidget);
    await pressText(tester, '取消');
    expect(byKey('mobile-toolbar-editor-page'), findsOneWidget);

    // The page and the work are there until the question is answered.
    final before = c.activePage;
    for (final failure in ['磁盘已满', null]) {
      c.failure = failure;
      final left = goToPage(c, AppPage.settings);
      await tester.pumpAndSettle();
      expect(find.text('「候选工具栏」有未保存的修改。'), findsOneWidget);
      expect(byKey('mobile-toolbar-editor-page'), findsOneWidget);
      expect(c.activePage, before);
      await pressText(tester, '保存');
      expect(find.text('「候选工具栏」有未保存的修改。'), findsNothing);
      expect(await left, failure == null);
      if (failure == null) continue;
      expect(byKey('mobile-toolbar-editor-page'), findsOneWidget);
      expect(
        tester.widget<AppButton>(byKey('toolbar-save-button')).onPress,
        isNotNull,
      );
      expect(find.widgetWithText(NoticeBanner, failure), findsOneWidget);
    }
    expect(byKey('mobile-toolbar-editor-page'), findsNothing);
    expect(c.activePage, AppPage.settings);
    expect(_ids(c), [..._defaults, 'undo']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('what changes while it is saved is kept', (tester) async {
    final c = await _open(tester, size: const Size(700, 2400));
    await press(tester, byKey('toolbar-add-custom'));
    final gate = Completer<void>();
    c.gate = gate.future;
    await tester.tap(byKey('toolbar-save-button'));
    await tester.pump();
    await tester.enterText(byKey('toolbar-label-input-custom_1'), '贴');
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();
    expect(_ids(c), [..._defaults, 'custom_1']);
    expect(find.text('贴'), findsWidgets);

    await _save(tester);
    expect(c.toolbars, hasLength(2));
    expect(c.toolbars.last.last['label'], '贴');
    expect(
      tester.widget<AppButton>(byKey('toolbar-save-button')).onPress,
      isNull,
    );
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
  });
}
