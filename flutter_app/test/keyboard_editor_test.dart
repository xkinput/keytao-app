import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/key_panel.dart' show KeyTab;
import 'package:keytao/src/ui/mobile_keyboard_preview.dart';
import 'package:keytao/src/ui/shell_frame.dart';

import 'keyboard_fixture.dart';

const _phone = Size(430, 960);
const _wide = Size(1200, 860);

/// Opens the editor on the keyboard in use, with [change] in its document.
Future<KeyboardController> _open(
  WidgetTester tester, {
  Size size = _phone,
  BridgePlatform platform = BridgePlatform.android,
  void Function(Map<String, dynamic> layout)? change,
}) async {
  final c = KeyboardController(platform);
  final keyboard = c.keyboards.first;
  final layout = jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
  change?.call(layout);
  c.documents[keyboard.id] = jsonEncode(layout);
  await openSections(tester, c, size);
  await press(tester, button('${keyboard.name}，详情与编辑'));
  expect(byKey('keyboard-detail-page'), findsOneWidget);
  return c;
}

/// Presses a key of the live keyboard.
Future<void> _key(WidgetTester tester, int row, int column) =>
    press(tester, byKey('keyboard-editable-key-$row-$column'));

Future<void> _type(WidgetTester tester, Finder field, String text) async {
  await tester.ensureVisible(field);
  await tester.enterText(field, text);
  await tester.pumpAndSettle();
}

Future<void> _tab(WidgetTester tester, KeyTab tab) =>
    press(tester, segment('inspector-tabs', tab));

/// Picks [option] in the select [select].
Future<void> _pick(WidgetTester tester, Finder select, String option) async {
  await press(tester, select);
  await press(tester, entry(option));
}

/// The select 指令类型 or its target in the open command.
Finder _select(String end) => find.byWidgetPredicate((widget) {
  final key = widget.key;
  return key is ValueKey<String> && key.value.endsWith(end);
});

String _text(WidgetTester tester, String key) => tester
    .widget<EditableText>(
      find.descendant(of: byKey(key), matching: find.byType(EditableText)),
    )
    .controller
    .text;

Future<void> _save(WidgetTester tester) =>
    press(tester, byKey('keyboard-save'));

/// Lets the toast go.
Future<void> _done(WidgetTester tester) async {
  expect(tester.takeException(), isNull);
  await tester.pump(const Duration(seconds: 5));
}

void main() {
  testWidgets('a key is edited on the live keyboard and saved', (tester) async {
    final asciiRows = [
      [
        {'label': 'p', 'value': 'p'},
        {
          'label': 'En',
          'action': {'type': 'mode', 'value': 'toggle'},
        },
      ],
    ];
    final c = await _open(
      tester,
      change: (layout) {
        (layout['rows'][1] as List).add({
          'label': '⇧',
          'action': {'type': 'shift'},
        });
        layout['asciiRows'] = asciiRows;
      },
    );
    final stage = byKey('keyboard-detail-live-preview');
    expect(stage, findsOneWidget);
    expect(byKey('keyboard-key-inspector'), findsOneWidget);
    expect(find.text('使用中'), findsOneWidget);

    // A function key's icon is edited apart from its action.
    expect(byKey('key-icon-select'), findsNothing);
    await _key(tester, 1, 2);
    await _pick(tester, byKey('key-icon-select'), '实心');
    await _key(tester, 0, 1);
    expect(find.textContaining('第 1 行 · 第 2 键'), findsOneWidget);
    await _type(tester, byKey('key-label-input'), 'W!');
    expect(
      find.descendant(of: stage, matching: find.text('W!')),
      findsOneWidget,
    );
    await showHeader(tester);
    expect(find.text('未保存'), findsOneWidget);

    // A built-in keyboard is saved as an own one, which stays open.
    expect(find.text('保存为自定义'), findsOneWidget);
    await _save(tester);
    final (id, layout) = c.saved.single;
    expect(id, 'keytao.qwerty26');
    expect(layout['rows'][1][2]['icon'], 'filled');
    expect(layout['rows'][0][1]['label'], 'W!');
    expect(layout['asciiRows'], asciiRows);
    expect(c.takePendingToast(), '已保存为自定义键盘「标准 26 键（自定义）」并启用');
    expect(find.text('标准 26 键（自定义）'), findsOneWidget);
    expect(find.textContaining('第 1 行 · 第 2 键'), findsOneWidget);
    expect(find.text('保存为自定义'), findsNothing);
    await _type(tester, byKey('key-label-input'), 'V');
    await _save(tester);
    expect(c.saved.last.$1, 'my.qwerty26');
    await _done(tester);
  });

  testWidgets('what changes while it is saved is kept', (tester) async {
    final c = await _open(tester, size: _wide);
    await _key(tester, 0, 1);
    await _type(tester, byKey('key-label-input'), 'V');
    await showHeader(tester);
    var gate = Completer<void>();
    c.gate = gate.future;
    await tester.tap(byKey('keyboard-save'));
    await tester.pump();
    await tester.enterText(byKey('key-label-input'), 'VW');
    await tester.pump();
    gate.complete();
    c.gate = null;
    await tester.pumpAndSettle();
    expect(c.saved.single.$2['rows'][0][1]['label'], 'V');
    expect(_text(tester, 'key-label-input'), 'VW');
    // The keyboard is an own one now, with the name that it got.
    expect(find.text('标准 26 键（自定义）'), findsOneWidget);
    expect(find.text('未保存'), findsOneWidget);

    await _save(tester);
    final (id, layout) = c.saved.last;
    expect(id, 'my.qwerty26');
    expect(layout['name'], '标准 26 键（自定义）');
    expect(layout['rows'][0][1]['label'], 'VW');
    expect(find.text('未保存'), findsNothing);

    // A question that was open meanwhile still changes this keyboard.
    await _type(tester, byKey('key-label-input'), 'X');
    await showHeader(tester);
    gate = Completer<void>();
    c.gate = gate.future;
    await tester.tap(byKey('keyboard-save'));
    await tester.pump();
    await tester.ensureVisible(byKey('key-tool-delete'));
    await tester.pump();
    await tester.tap(byKey('key-tool-delete'));
    await tester.pump(const Duration(seconds: 1));
    gate.complete();
    c.gate = null;
    await tester.pumpAndSettle();
    await pressText(tester, '删键');
    expect(find.text('未保存'), findsOneWidget);
    final keys = (c.saved.last.$2['rows'][0] as List).length;
    await _save(tester);
    expect(c.saved.last.$2['rows'][0], hasLength(keys - 1));
    await _done(tester);
  });

  testWidgets('a text that is not finished outlives the first save', (
    tester,
  ) async {
    final c = await _open(tester, size: const Size(1200, 2400));
    await press(tester, find.bySemanticsLabel('整体布局'));
    await _type(tester, byKey('board-name'), '新键盘');
    final gate = Completer<void>();
    c.gate = gate.future;
    await tester.tap(byKey('keyboard-save'));
    await tester.pump();
    const field = 'group-row1-light-background';
    await tester.enterText(byKey(field), '#1234');
    await tester.pump();
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('保存为自定义'), findsNothing);
    expect(_text(tester, field), '#1234');
    expect(find.text('颜色格式不正确'), findsOneWidget);
    await _type(tester, byKey(field), '#123456');
    await _save(tester);
    final (id, layout) = c.saved.last;
    expect(id, 'my.qwerty26');
    expect(layout['keyGroups']['row1']['light']['background'], '#123456');
    await _done(tester);
  });

  testWidgets('English letters can be emptied without coming back', (
    tester,
  ) async {
    final c = await _open(
      tester,
      size: const Size(960, 860),
      change: (layout) => layout['asciiRows'] = [
        [
          {
            'label': 'q',
            'value': 'q',
            'longPress': {'type': 'input', 'value': '1'},
            'alternates': [
              {'label': '1', 'value': '1'},
              {
                'label': '123',
                'action': {'type': 'keyboardMode', 'value': 'numbers'},
              },
            ],
          },
          {'label': 'w', 'value': 'w'},
        ],
      ],
    );
    await press(tester, segment('keyboard-language', true));
    await _type(tester, byKey('key-label-input'), '');
    await _type(tester, byKey('key-value-input'), '');

    await _tab(tester, KeyTab.hold);
    await press(tester, byKey('alt-row-0'));
    expect(_text(tester, 'alt-label-0'), '1');
    expect(find.text('数字层'), findsOneWidget);
    // The one that moves stays open.
    await press(tester, byKey('alt-down-0'));
    expect(_text(tester, 'alt-label-1'), '1');
    await press(tester, byKey('alt-up-1'));
    expect(_text(tester, 'alt-label-0'), '1');
    await press(tester, byKey('alt-delete-0'));
    await press(tester, find.text('123'));
    await press(tester, byKey('alt-delete-0'));
    expect(find.text('未配置长按候选'), findsOneWidget);
    await press(tester, byKey('alt-add'));
    expect(_text(tester, 'alt-label-0'), '★');
    await press(tester, byKey('alt-delete-0'));

    await press(tester, find.text('长按动作'));
    await _pick(tester, _select('longPress-type'), '无');

    await _save(tester);
    final key = c.saved.single.$2['asciiRows'][0][0] as Map<String, dynamic>;
    expect(key, {'label': '', 'value': ''});
    await _done(tester);
  });

  testWidgets('long press candidates are saved in their order', (tester) async {
    final c = await _open(
      tester,
      size: const Size(960, 860),
      change: (layout) => layout['rows'] = [
        [
          {
            'label': 'q',
            'value': 'q',
            'longPress': {'type': 'input', 'value': '1'},
            'alternates': [
              {'label': '1', 'value': '1'},
              {
                'label': '123',
                'action': {'type': 'keyboardMode', 'value': 'numbers'},
              },
            ],
          },
          {'label': 'w', 'value': 'w'},
        ],
      ],
    );
    await _tab(tester, KeyTab.hold);
    await press(tester, byKey('alt-row-0'));
    await _type(tester, byKey('alt-label-0'), 'Custom');
    // Every type with a second choice starts with its first target.
    await _pick(tester, _select('alt-0-type'), '打开功能面板');
    expect(find.text('功能面板'), findsOneWidget);
    await _pick(tester, _select('alt-0-type'), '高级编辑命令');
    expect(find.text('编辑动作'), findsOneWidget);
    await _pick(tester, _select('alt-0-type'), '切换键盘层');
    await _pick(tester, _select('alt-0-target'), '返回上一层');
    await press(tester, byKey('alt-down-0'));
    await press(tester, byKey('alt-add'));
    await press(tester, byKey('alt-delete-2'));

    await press(tester, byKey('keyboard-layer-menu'));
    await press(tester, entry('数字层'));
    await press(tester, segment('keyboard-language', true));
    await _tab(tester, KeyTab.hold);
    await press(tester, byKey('alt-add'));
    await press(tester, byKey('alt-delete-0'));
    await press(tester, byKey('alt-add'));
    await _save(tester);
    final layout = c.saved.single.$2;
    expect(layout['rows'][0][0]['alternates'], [
      {
        'label': '123',
        'action': {'type': 'keyboardMode', 'value': 'numbers'},
      },
      {
        'label': 'Custom',
        'action': {'type': 'keyboardMode', 'value': 'back'},
      },
    ]);
    expect(layout['numberRows'][0][0]['asciiAlternates'], [
      {
        'label': '★',
        'action': {'type': 'input', 'value': '★'},
      },
    ]);
    await _done(tester);
  });

  testWidgets('a computer shows the settings beside the keyboard', (
    tester,
  ) async {
    await _open(tester, size: _wide, platform: BridgePlatform.macOs);
    final keyboard = tester.getRect(find.byType(MobileKeyboardPreview));
    final settings = tester.getRect(byKey('keyboard-key-inspector'));
    expect(keyboard.width, lessThanOrEqualTo(400));
    expect(keyboard.height, lessThanOrEqualTo(370));
    expect(settings.left, greaterThan(keyboard.right));
    await _done(tester);
  });

  testWidgets('leaving with unsaved work asks', (tester) async {
    final c = await _open(tester);
    await _type(tester, byKey('key-label-input'), 'X');

    await press(tester, button('返回'));
    expect(find.text('「标准 26 键」有未保存的修改。'), findsOneWidget);
    await pressText(tester, '取消');
    expect(byKey('keyboard-detail-page'), findsOneWidget);

    // A failed save keeps the page and the work.
    c.failure = '磁盘已满';
    await press(tester, button('返回'));
    await pressText(tester, '保存');
    expect(find.widgetWithText(NoticeBanner, '磁盘已满'), findsOneWidget);
    expect(find.text('未保存'), findsOneWidget);
    expect(_text(tester, 'key-label-input'), 'X');

    c.failure = null;
    await press(tester, button('返回'));
    await pressText(tester, '放弃修改');
    expect(byKey('keyboard-detail-page'), findsNothing);
    expect(byKey('keyboard-profile-grid'), findsOneWidget);
    expect(c.saved, isEmpty);

    // Without a change there is no question.
    await press(tester, button('标准 26 键，详情与编辑'));
    await press(tester, button('返回'));
    expect(byKey('keyboard-detail-page'), findsNothing);
    await _done(tester);
  });

  for (final library in [false, true]) {
    testWidgets('another main page asks about unsaved work, '
        '${library ? 'from the library' : 'from the section'}', (tester) async {
      final KeyboardController c;
      if (library) {
        c = KeyboardController();
        await openSections(tester, c, _phone);
        await press(tester, byKey('keyboard-library-more-button'));
        await press(tester, byKey('keyboard-edit-keytao.qwerty26'));
      } else {
        c = await _open(tester);
      }
      await _type(tester, byKey('key-label-input'), 'X');
      final before = c.activePage;

      /// Goes to another page and answers the question. The page and the work
      /// are still there while it is open.
      Future<bool> leave(String answer) async {
        final left = goToPage(c, AppPage.settings);
        await tester.pumpAndSettle();
        expect(c.activePage, before);
        expect(byKey('keyboard-detail-page'), findsOneWidget);
        expect(find.text('「标准 26 键」有未保存的修改。'), findsOneWidget);
        await pressText(tester, answer);
        expect(find.text('「标准 26 键」有未保存的修改。'), findsNothing);
        return left;
      }

      expect(await leave('取消'), isFalse);
      expect(_text(tester, 'key-label-input'), 'X');

      // A failed save keeps the page, which says why.
      c.failure = '磁盘已满';
      expect(await leave('保存'), isFalse);
      expect(find.widgetWithText(NoticeBanner, '磁盘已满'), findsOneWidget);
      expect(_text(tester, 'key-label-input'), 'X');
      expect(c.saved, isEmpty);

      c.failure = null;
      expect(await leave('保存'), isTrue);
      expect(c.activePage, AppPage.settings);
      expect(byKey('keyboard-detail-page'), findsNothing);
      expect(c.saved.single.$2['rows'][0][0]['label'], 'X');
      await _done(tester);
    });
  }

  testWidgets('arrow keys choose a key', (tester) async {
    await _open(tester);
    final focus = Focus.of(tester.element(byKey('keyboard-editable-key-0-0')))
      ..requestFocus();
    await tester.pump();
    expect(focus.debugLabel, 'keyboard keys');
    for (final (key, place) in [
      (LogicalKeyboardKey.arrowRight, '第 1 行 · 第 2 键'),
      (LogicalKeyboardKey.arrowRight, '第 1 行 · 第 2 键'),
      (LogicalKeyboardKey.arrowDown, '第 2 行 · 第 2 键'),
      (LogicalKeyboardKey.arrowLeft, '第 2 行 · 第 1 键'),
      (LogicalKeyboardKey.arrowUp, '第 1 行 · 第 1 键'),
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
      expect(find.textContaining(place), findsOneWidget);
    }
  });

  testWidgets('layers are added and deleted', (tester) async {
    final c = await _open(tester);
    Future<void> layer(String name) async {
      await press(tester, byKey('keyboard-layer-menu'));
      await press(tester, entry(name));
    }

    await layer('新建层');
    final field = find.descendant(
      of: find.byType(DialogPane),
      matching: find.byType(EditableText),
    );
    for (final (name, error) in const [
      ('', '请填写层名称'),
      ('numbers', '不能与内置层名称冲突'),
    ]) {
      await tester.enterText(field, name);
      await pressText(tester, '创建');
      expect(find.text(error), findsOneWidget);
    }
    await tester.enterText(field, 'pad');
    await pressText(tester, '创建');
    expect(
      find.descendant(
        of: byKey('keyboard-layer-menu'),
        matching: find.text('pad'),
      ),
      findsOneWidget,
    );
    await layer('新建层');
    await tester.enterText(field, 'pad');
    await pressText(tester, '创建');
    expect(find.text('已有同名键盘层'), findsOneWidget);
    await pressText(tester, '取消');

    await layer('删除 pad');
    await pressText(tester, '取消');
    await _save(tester);
    expect((c.saved.last.$2['layers'] as Map).keys, ['pad']);
    await tester.pump(const Duration(seconds: 5));
    await layer('删除 pad');
    await pressText(tester, '删除');
    await _save(tester);
    expect(c.saved.last.$2['layers'], isEmpty);
    await _done(tester);
  });

  testWidgets('keys and rows are added, moved and deleted', (tester) async {
    final c = await _open(tester, size: _wide);
    AppButton tool(String id) =>
        tester.widget<AppButton>(byKey('key-tool-$id'));
    Future<void> run(String id) => press(tester, byKey('key-tool-$id'));

    expect(tool('left').onPress, isNull);
    await run('right');
    expect(tool('right').onPress, isNull);
    await run('copy');
    await run('row-below');
    await run('row-delete');
    await pressText(tester, '取消');
    await run('row-delete');
    expect(find.text('这一行的 3 个按键会一起删除。'), findsOneWidget);
    await press(
      tester,
      find.descendant(of: find.byType(DialogPane), matching: find.text('删本行')),
    );
    await _key(tester, 0, 2);
    await run('delete');
    expect(find.text('删除按键「q」？'), findsOneWidget);
    await pressText(tester, '取消');
    await run('delete');
    await press(
      tester,
      find.descendant(of: find.byType(DialogPane), matching: find.text('删键')),
    );
    await _save(tester);
    final rows = c.saved.single.$2['rows'] as List;
    expect(rows, hasLength(2));
    expect([for (final key in rows.first as List) key['label']], ['w', 'q']);
    await _done(tester);
  });

  testWidgets('the last key and the last row stay', (tester) async {
    await _open(
      tester,
      size: _wide,
      change: (layout) => layout['rows'] = [
        [
          {'label': 'q', 'value': 'q'},
        ],
      ],
    );
    for (final id in ['delete', 'row-delete', 'left', 'right']) {
      expect(
        tester.widget<AppButton>(byKey('key-tool-$id')).onPress,
        isNull,
        reason: id,
      );
    }
  });

  testWidgets('a keyboard that does not load can be tried again', (
    tester,
  ) async {
    final c = KeyboardController()..failure = '键盘文件损坏';
    await openSections(tester, c, _phone);
    await press(tester, button('标准 26 键，详情与编辑'));
    expect(find.text('键盘文件损坏'), findsOneWidget);
    expect(byKey('keyboard-save'), findsNothing);
    c.failure = null;
    await pressText(tester, '重试');
    expect(byKey('keyboard-key-inspector'), findsOneWidget);
    expect(find.text('键盘文件损坏'), findsNothing);
  });

  testWidgets('the whole layout is edited', (tester) async {
    final c = await _open(tester);
    await press(tester, find.bySemanticsLabel('整体布局'));
    await _type(tester, byKey('board-name'), '新键盘');
    await _type(tester, byKey('board-recommendedSchemas'), 'keytao，keydo x');
    await _pick(tester, byKey('board-numberRow'), '不显示独立数字行');
    await press(tester, segment('board-hintAlign', 'center'));
    // What is not a colour stays out of the document.
    await _type(tester, byKey('group-row1-light-background'), '#12345');
    expect(find.text('颜色格式不正确'), findsOneWidget);
    await _type(tester, byKey('group-row1-dark-background'), '#123456');
    // The keyboards read six or eight digits after a '#'.
    await _type(tester, byKey('group-row1-light-foreground'), '#aBc');
    await _type(tester, byKey('group-row1-dark-foreground'), 'F5DEB380');
    expect(find.text('颜色格式不正确'), findsOneWidget);
    await press(tester, byKey('group-add'));
    expect(byKey('group-group2'), findsOneWidget);
    await _save(tester);
    final layout = c.saved.single.$2;
    expect(layout['name'], '新键盘');
    expect(layout['recommendedSchemas'], ['keytao', 'keydo', 'x']);
    expect(layout['numberRow'], 'disabled');
    expect(layout['hintAlign'], 'center');
    expect(layout['keyGroups']['row1']['light']['background'], '#F5DEB3');
    expect(layout['keyGroups']['row1']['dark']['background'], '#123456');
    expect(layout['keyGroups']['row1']['light']['foreground'], '#aaBBcc');
    expect(layout['keyGroups']['row1']['dark']['foreground'], '#F5DEB380');

    await press(tester, byKey('group-delete-group2'));
    await pressText(tester, '取消');
    expect(byKey('group-group2'), findsOneWidget);
    await press(tester, byKey('group-delete-group2'));
    await pressText(tester, '删除');
    expect(byKey('group-group2'), findsNothing);
    await _done(tester);
  });

  testWidgets('the raw text must be a layout', (tester) async {
    await _open(tester);
    await _tab(tester, KeyTab.act);
    await press(tester, byKey('key-command-action'));
    expect(_select('action-type'), findsOneWidget);
    await press(tester, byKey('keyboard-more'));
    await press(tester, entry('原始 JSON'));
    for (final (text, error) in const [
      ('{', 'JSON 解析失败'),
      ('{"rows": []}', '必须包含非空 rows 字段'),
    ]) {
      await tester.enterText(byKey('keyboard-json'), text);
      await pressText(tester, '应用到预览');
      expect(find.textContaining(error), findsOneWidget);
    }
    await tester.enterText(
      byKey('keyboard-json'),
      '{"name": "J", "rows": [[{"label": "Z"}]]}',
    );
    await pressText(tester, '应用到预览');
    expect(byKey('keyboard-json'), findsNothing);
    // Applying raw JSON closes any open command or alternate row.
    expect(_select('action-type'), findsNothing);
    await _tab(tester, KeyTab.show);
    expect(_text(tester, 'key-label-input'), 'Z');
    expect(find.text('未保存'), findsOneWidget);
  });

  testWidgets('a copy opens in the editor, after the question', (tester) async {
    final c = await _open(tester);
    await _type(tester, byKey('key-label-input'), 'X');
    Future<void> menu(String name) async {
      await press(tester, byKey('keyboard-more'));
      await press(tester, entry(name));
    }

    await menu('复制副本');
    await pressText(tester, '取消');
    expect(c.keyboards, hasLength(6));
    await menu('复制副本');
    await pressText(tester, '放弃修改');
    expect(c.keyboards, hasLength(7));
    expect(find.text('标准 26 键（副本）'), findsOneWidget);
    expect(_text(tester, 'key-label-input'), 'q');
    await tester.pump(const Duration(seconds: 5));

    // The copy is not in use yet.
    await press(tester, byKey('keyboard-apply'));
    expect(c.applied, [c.keyboards.last.id]);
    expect(find.text('使用中'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await menu('重命名');
    await tester.enterText(
      find.descendant(
        of: find.byType(DialogPane),
        matching: find.byType(EditableText),
      ),
      '第二',
    );
    await pressText(tester, '确定');
    expect(find.text('第二'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await menu('删除');
    await pressText(tester, '删除');
    expect(byKey('keyboard-detail-page'), findsNothing);
    expect(c.keyboards, hasLength(6));
    await _done(tester);
  });

  testWidgets('unknown JSON fields survive editing and saving', (tester) async {
    final c = await _open(
      tester,
      size: _wide,
      change: (layout) {
        layout['unknownTop'] = {'nested': [1, 2, 3]};
        (layout['rows'][0][0] as Map<String, dynamic>)['unknownKeyProp'] =
            'preserved';
      },
    );
    await _type(tester, byKey('key-label-input'), 'Q!');
    await _save(tester);
    final saved = c.saved.single.$2;
    expect(saved['unknownTop'], {'nested': [1, 2, 3]});
    expect(saved['rows'][0][0]['unknownKeyProp'], 'preserved');
    expect(saved['rows'][0][0]['label'], 'Q!');
    await _done(tester);
  });

  testWidgets('mnemonics start off when opening a keyboard and can toggle on', (
    tester,
  ) async {
    await _open(
      tester,
      size: _wide,
      change: (layout) {
        layout['hasMnemonics'] = true;
        (layout['rows'][0][0] as Map<String, dynamic>)['mnemonic'] = {
          'top': 'zh',
          'bottomLines': ['iu ua'],
        };
      },
    );
    bool mnemonicsOn() => tester
        .widget<MobileKeyboardPreview>(find.byType(MobileKeyboardPreview))
        .mnemonicHintsOverride!;
    expect(mnemonicsOn(), isFalse);
    await press(tester, button('助记'));
    expect(mnemonicsOn(), isTrue);
    await _done(tester);
  });

  testWidgets('unsaved changes ask on back gesture and window close', (
    tester,
  ) async {
    final c = await _open(tester, size: _wide);
    await _type(tester, byKey('key-label-input'), 'Z');

    // Back gesture / Escape pop route.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('「标准 26 键」有未保存的修改。'), findsOneWidget);
    await pressText(tester, '取消');
    expect(byKey('keyboard-detail-page'), findsOneWidget);

    // Window close.
    final closing = mayCloseWindow(c);
    await tester.pumpAndSettle();
    expect(find.text('「标准 26 键」有未保存的修改。'), findsOneWidget);
    await pressText(tester, '取消');
    expect(await closing, isFalse);
    expect(byKey('keyboard-detail-page'), findsOneWidget);

    final closingDrop = mayCloseWindow(c);
    await tester.pumpAndSettle();
    await pressText(tester, '放弃修改');
    expect(await closingDrop, isTrue);
    expect(byKey('keyboard-detail-page'), findsNothing);
    await _done(tester);
  });

  testWidgets(
    'a 300 dp board on an 844 phone gives 229 in live preview and 300 on card',
    (tester) async {
      const phone844 = Size(390, 844);
      final c = KeyboardController(BridgePlatform.ios);
      final baseLayout =
          jsonDecode(c.keyboards.first.previewLayoutJson)
              as Map<String, dynamic>;
      final lsspLayout = {
        ...baseLayout,
        'id': 'keytao.lssp_3x5',
        'name': '李氏三拼 3×5',
        'height': 300,
        'candidateBarHeight': 50,
        'rows': [
          for (var r = 0; r < 5; r++)
            [
              for (final ch in const ['a', 'b', 'c', 'd', 'e'])
                {'label': '$ch$r', 'value': '$ch$r'},
            ],
        ],
      };
      final lsspJson = jsonEncode(lsspLayout);
      c.documents['keytao.lssp_3x5'] = lsspJson;
      final lsspSummary = KeyboardSummaryDto(
        id: 'keytao.lssp_3x5',
        name: '李氏三拼 3×5',
        builtIn: true,
        current: false,
        hasMnemonics: false,
        recommendedSchemas: const ['triple_pinyin_lssp'],
        previewLayoutJson: lsspJson,
      );
      c.keyboards = [
        lsspSummary,
        ...c.keyboards.where((k) => k.id != 'keytao.lssp_3x5'),
      ];

      // Card thumbnail keeps the board's own 300 dp height on an 844 phone.
      await openSections(tester, c, phone844);
      final cardPreview = find.descendant(
        of: byKey('keyboard-card-keytao.lssp_3x5'),
        matching: find.byType(MobileKeyboardPreview),
      );
      final cardAspect = tester
          .widget<AspectRatio>(
            find.descendant(of: cardPreview, matching: find.byType(AspectRatio)),
          )
          .aspectRatio;
      expect(390 / cardAspect, closeTo(300, 0.5));

      // The editor shows the height that is edited and saved, not the one the
      // built-in keyboard takes from the screen.
      await press(tester, button('李氏三拼 3×5，详情与编辑'));
      final liveStage = byKey('keyboard-detail-live-preview');
      final liveAspect = tester
          .widget<AspectRatio>(
            find.descendant(of: liveStage, matching: find.byType(AspectRatio)),
          )
          .aspectRatio;
      expect(390 / liveAspect, closeTo(300, 0.5));
      final lsspStageSize = tester.getSize(liveStage);
      await press(tester, button('返回'));

      // Stage keeps the same fixed size for both 4-row boards.
      final firstBoard = c.keyboards[1];
      final secondBoard = c.keyboards[2];
      await tester.ensureVisible(button('${firstBoard.name}，详情与编辑'));
      await tester.pumpAndSettle();
      await press(tester, button('${firstBoard.name}，详情与编辑'));
      final firstStageSize = tester.getSize(liveStage);
      await press(tester, button('返回'));

      await tester.ensureVisible(button('${secondBoard.name}，详情与编辑'));
      await tester.pumpAndSettle();
      await press(tester, button('${secondBoard.name}，详情与编辑'));
      final secondStageSize = tester.getSize(liveStage);
      expect(firstStageSize, secondStageSize);
      expect(lsspStageSize, firstStageSize);
      await _done(tester);
    },
  );

  testWidgets('edits key side blanks and lists row gap before column gap', (
    tester,
  ) async {
    final c = await _open(tester, size: _wide, platform: BridgePlatform.macOs);
    expect(byKey('key-gap-left'), findsOneWidget);
    expect(byKey('key-gap-right'), findsOneWidget);
    expect(
      tester.getTopLeft(byKey('key-gap-left')).dy,
      greaterThan(tester.getTopLeft(byKey('key-weight')).dy),
    );
    expect(
      tester.getTopLeft(byKey('key-gap-right')).dy,
      greaterThan(tester.getTopLeft(byKey('key-gap-left')).dy),
    );

    tester.widget<AppSlider>(byKey('key-gap-left')).onChanged?.call(0.5);
    tester.widget<AppSlider>(byKey('key-gap-right')).onChanged?.call(1.0);
    await tester.pumpAndSettle();
    await _save(tester);
    final savedKey = c.saved.single.$2['rows'][0][0] as Map<String, dynamic>;
    expect(savedKey['gapLeft'], 0.5);
    expect(savedKey['gapRight'], 1.0);

    // Setting back to 0 drops the field from the saved key.
    tester.widget<AppSlider>(byKey('key-gap-left')).onChanged?.call(0.0);
    await tester.pumpAndSettle();
    await _save(tester);
    final clearedKey = c.saved.last.$2['rows'][0][0] as Map<String, dynamic>;
    expect(clearedKey.containsKey('gapLeft'), isFalse);
    expect(clearedKey['gapRight'], 1.0);

    // Switch to board geometry: 行间距 comes before 列间距.
    await press(tester, find.text('整体布局').last);
    expect(find.text('行间距'), findsOneWidget);
    expect(find.text('列间距'), findsOneWidget);
    expect(
      tester.getTopLeft(byKey('board-verticalGap')).dy,
      lessThan(tester.getTopLeft(byKey('board-horizontalGap')).dy),
    );
    await _done(tester);
  });

  testWidgets('height and row gap show at one scale and are what is saved', (
    tester,
  ) async {
    final c = await _open(
      tester,
      change: (layout) => layout
        ..['adaptiveHeight'] = true
        ..['rows'] = [
          for (final keys in const ['qwer', 'asdf', 'zxcv', 'bnm'])
            [
              for (final key in keys.split('')) {'label': key, 'value': key},
            ],
        ],
    );
    await press(tester, find.text('整体布局').last);
    final stage = byKey('keyboard-detail-live-preview');
    final preview = find.descendant(
      of: stage,
      matching: find.byType(MobileKeyboardPreview),
    );
    AppSlider slider(String field) => tester.widget(byKey('board-$field'));
    Future<Rect> drawn(String field, double value) async {
      slider(field).onChanged!(value);
      await tester.pumpAndSettle();
      return tester.getRect(preview);
    }

    final room = tester.getRect(stage);
    final low = await drawn('height', 160);
    final high = await drawn('height', 420);
    expect(high.width, closeTo(low.width, 0.1));
    expect(high.height / low.height, closeTo(420 / 160, 0.01));
    expect(high.bottom, closeTo(low.bottom, 0.1));
    expect(tester.getRect(stage), room);

    // Four rows of at least 36: that is where the gap ends.
    await drawn('height', 200);
    expect(slider('verticalGap').max, 14);
    await drawn('height', 300);
    expect(slider('verticalGap').max, 20);

    double gap() =>
        tester.getTopLeft(byKey('keyboard-preview-key-a')).dy -
        tester.getBottomLeft(byKey('keyboard-preview-key-q')).dy;
    await drawn('verticalGap', 4);
    final small = gap();
    await drawn('verticalGap', 16);
    expect(gap() / small, closeTo(4, 0.1));

    await _save(tester);
    final saved = c.saved.single.$2;
    expect(saved['height'], 300);
    expect(saved['verticalGap'], 16);
    expect(saved['adaptiveHeight'], isFalse);
    await _done(tester);
  });

  testWidgets('edits symbol page entries in Section D grid', (tester) async {
    final c = await _open(
      tester,
      size: _wide,
      platform: BridgePlatform.macOs,
      change: (layout) {
        layout['symbolRows'] = [
          [
            {'label': '中文', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
            {'label': '英文', 'action': {'type': 'keyboardMode', 'value': 'symbols_en'}},
          ],
          [
            {'label': '【', 'value': '【'},
            {'label': '】', 'value': '】'},
          ],
          [
            {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
            {'label': '空格', 'action': {'type': 'space'}},
          ],
        ];
        layout['layers'] = {
          ...(layout['layers'] as Map<String, dynamic>? ?? const {}),
          'symbols_en': [
            [
              {'label': '中文', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
              {'label': '英文', 'action': {'type': 'keyboardMode', 'value': 'symbols_en'}},
            ],
            [
              {'label': '[', 'value': '['},
              {'label': ']', 'value': ']'},
            ],
            [
              {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
              {'label': '空格', 'action': {'type': 'space'}},
            ],
          ],
        };
      },
    );

    // Open 符号层: Section D page opens with the first entry (row 2, col 1: 【) selected.
    await press(tester, byKey('keyboard-layer-menu'));
    await press(tester, entry('符号层'));
    expect(byKey('mobile-tabbed-page'), findsOneWidget);
    expect(find.textContaining('第 2 行 · 第 1 键「【」'), findsOneWidget);

    // Tap the second entry in the grid and edit its label.
    await _key(tester, 1, 1);
    expect(find.textContaining('第 2 行 · 第 2 键「】」'), findsOneWidget);
    await _type(tester, byKey('key-label-input'), '》');

    // First tap on a header tab SELECTS that tab key (row 1, col 2: 英文) instead of switching layers.
    await press(tester, byKey('keyboard-editable-key-0-1'));
    expect(find.textContaining('第 1 行 · 第 2 键「英文」'), findsOneWidget);
    await _type(tester, byKey('key-label-input'), '西文');

    // Insert a tab after the selected tab by touch; it stays in tabbed mode and is selected.
    await press(tester, button('右加键'));
    expect(find.textContaining('第 1 行 · 第 3 键「新」'), findsOneWidget);
    expect(byKey('mobile-tabbed-page'), findsOneWidget);
    // Delete the newly inserted tab key.
    await press(tester, button('删键'));
    await pressText(tester, '删键');
    expect(find.textContaining('第 1 行 · 第 2 键「西文」'), findsOneWidget);

    // Second tap on the ALREADY-SELECTED tab opens its target layer (symbols_en).
    await press(tester, byKey('keyboard-editable-key-0-1'));
    expect(find.textContaining('第 2 行 · 第 1 键「[」'), findsOneWidget);

    // Save and verify body entry, renamed tab, AND untouched footer row in file.
    await _save(tester);
    final saved = c.saved.single.$2;
    expect(saved['symbolRows'][0][1]['label'], '西文');
    expect(saved['symbolRows'][1][1]['label'], '》');
    expect(saved['symbolRows'][2], [
      {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
      {'label': '空格', 'action': {'type': 'space'}},
    ]);

    // Deleting the only body row leaves an empty page with an add-first-entry control;
    // the footer row is never selected or deleted.
    await press(tester, button('删本行'));
    await pressText(tester, '删本行');
    expect(byKey('mobile-tabbed-add-entry'), findsOneWidget);
    expect(find.textContaining('第 1 行 · 第 1 键'), findsOneWidget);
    await press(tester, byKey('mobile-tabbed-add-entry'));
    expect(find.textContaining('第 2 行 · 第 1 键「新」'), findsOneWidget);
    await _done(tester);
  });

  testWidgets(
    'tabbed editor shows and lets users tap every tab regardless of target while plain preview still filters',
    (tester) async {
      Map<String, dynamic>? savedLayout;
      final c = await _open(
        tester,
        size: _wide,
        platform: BridgePlatform.macOs,
        change: (layout) {
          layout['symbolRows'] = [
            [
              {'label': '中文', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
              {'label': '英文', 'action': {'type': 'keyboardMode', 'value': 'symbols_en'}},
              {'label': '缺失', 'action': {'type': 'keyboardMode', 'value': 'missing_layer'}},
            ],
            [
              {'label': '【', 'value': '【'},
              {'label': '】', 'value': '】'},
            ],
            [
              {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
              {'label': '空格', 'action': {'type': 'space'}},
            ],
          ];
          layout['layers'] = {
            ...(layout['layers'] as Map<String, dynamic>? ?? const {}),
            'symbols_en': [
              [
                {'label': '中文', 'action': {'type': 'keyboardMode', 'value': 'symbols'}},
                {'label': '英文', 'action': {'type': 'keyboardMode', 'value': 'symbols_en'}},
              ],
              [
                {'label': '[', 'value': '['},
                {'label': ']', 'value': ']'},
              ],
              [
                {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
                {'label': '空格', 'action': {'type': 'space'}},
              ],
            ],
            'symbols_emoji_smileys': [
              [
                {'label': '最近', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_recent'}},
                {'label': '笑脸', 'action': {'type': 'keyboardMode', 'value': 'symbols_emoji_smileys'}},
                {'label': '自定', 'action': {'type': 'keyboardMode', 'value': 'my_custom'}},
              ],
              [
                {'label': '😀', 'value': '😀'},
                {'label': '😂', 'value': '😂'},
              ],
              [
                {'label': 'ABC', 'action': {'type': 'keyboardMode', 'value': 'letters'}},
                {'label': '空格', 'action': {'type': 'space'}},
              ],
            ],
            'my_custom': [
              [
                {'label': '☆', 'value': '☆'},
              ],
            ],
          };
          savedLayout = jsonDecode(jsonEncode(layout)) as Map<String, dynamic>;
        },
      );

      // 1. Open symbols layer: missing-layer tab is visible and tappable.
      await press(tester, byKey('keyboard-layer-menu'));
      await press(tester, entry('符号层'));
      expect(byKey('mobile-tabbed-page'), findsOneWidget);
      expect(byKey('keyboard-editable-key-0-2'), findsOneWidget);
      await press(tester, byKey('keyboard-editable-key-0-2'));
      expect(find.textContaining('第 1 行 · 第 3 键「缺失」'), findsOneWidget);
      // Second tap on missing-layer tab does not crash and keeps the page open.
      await press(tester, byKey('keyboard-editable-key-0-2'));
      expect(byKey('mobile-tabbed-page'), findsOneWidget);

      // 2. Add a tab after 英文 (col 1 -> new key at col 2).
      await press(tester, byKey('keyboard-editable-key-0-1'));
      expect(find.textContaining('第 1 行 · 第 2 键「英文」'), findsOneWidget);
      await press(tester, button('右加键'));
      expect(find.textContaining('第 1 行 · 第 3 键「新」'), findsOneWidget);

      // 3. Choose 切换键盘层 (default target is 'numbers'): tab stays visible and tappable!
      await press(tester, byKey('key-command-action'));
      await _pick(tester, _select('action-type'), '切换键盘层');
      expect(byKey('keyboard-editable-key-0-2'), findsOneWidget);

      // Tap another tab, then tap back to the 'numbers'-targeted tab.
      await press(tester, byKey('keyboard-editable-key-0-0'));
      expect(find.textContaining('第 1 行 · 第 1 键「中文」'), findsOneWidget);
      await press(tester, byKey('keyboard-editable-key-0-2'));
      expect(find.textContaining('第 1 行 · 第 3 键「新」'), findsOneWidget);

      // 4. Choose target layer symbols_en.
      await press(tester, byKey('key-command-action'));
      await _pick(tester, _select('action-target'), 'symbols_en');
      expect(byKey('keyboard-editable-key-0-2'), findsOneWidget);

      // 5. Move left -> becomes col 1.
      await press(tester, button('左移'));
      expect(find.textContaining('第 1 行 · 第 2 键「新」'), findsOneWidget);
      expect(byKey('keyboard-editable-key-0-1'), findsOneWidget);

      // 6. Delete the added tab.
      await press(tester, button('删键'));
      await pressText(tester, '删键');
      expect(find.textContaining('第 1 行 · 第 2 键「英文」'), findsOneWidget);
      expect(byKey('keyboard-editable-key-0-3'), findsNothing);

      // 7. Open emoji page: every tab (including recent & own layer name) is visible and tappable.
      await press(tester, byKey('keyboard-layer-menu'));
      await press(tester, entry('symbols_emoji_smileys'));
      expect(byKey('mobile-tabbed-page'), findsOneWidget);
      expect(byKey('keyboard-editable-key-0-0'), findsOneWidget);
      expect(byKey('keyboard-editable-key-0-1'), findsOneWidget);
      expect(byKey('keyboard-editable-key-0-2'), findsOneWidget);
      await press(tester, byKey('keyboard-editable-key-0-2'));
      expect(find.textContaining('第 1 行 · 第 3 键「自定」'), findsOneWidget);

      // 8. Undo (discard unsaved edits) leaves saved document unchanged.
      await showHeader(tester);
      await press(tester, button('返回'));
      await pressText(tester, '放弃修改');
      expect(byKey('keyboard-detail-page'), findsNothing);
      expect(c.saved, isEmpty);

      // 9. Plain preview (without onKeyTap / editorMode) still filters targets.
      final theme = c.resolveCandidatePanelPreview(
        colorScheme: UiColorSchemeDto.light,
        accentColor: '#3B73D9',
        fontSize: 18,
        systemDark: false,
      );
      final previewLayout = jsonDecode(jsonEncode(savedLayout)) as Map<String, dynamic>;
      (previewLayout['symbolRows'][0] as List).add({
        'label': '数字',
        'action': {'type': 'keyboardMode', 'value': 'numbers'},
      });
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 390,
            child: MobileKeyboardPreview(
              theme: theme,
              schemeName: '键道6',
              layoutOverride: previewLayout,
              layerName: 'symbols',
              showToolbar: false,
              fullHeight: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(byKey('mobile-tabbed-tab-symbols'), findsOneWidget);
      expect(byKey('mobile-tabbed-tab-numbers'), findsNothing);

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 390,
            child: MobileKeyboardPreview(
              theme: theme,
              schemeName: '键道6',
              layoutOverride: previewLayout,
              layerName: 'symbols_emoji_smileys',
              showToolbar: false,
              fullHeight: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(byKey('mobile-tabbed-tab-symbols_emoji_smileys'), findsOneWidget);
      expect(byKey('mobile-tabbed-tab-symbols_emoji_recent'), findsNothing);
      expect(byKey('mobile-tabbed-tab-my_custom'), findsNothing);
      await _done(tester);
    },
  );
}
