import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/key_panel.dart' show KeyTab;
import 'package:keytao/src/ui/features/keyboard/keyboard_editor.dart';
import 'package:keytao/src/ui/features/keyboard/toolbar_editor.dart';
import 'package:keytao/src/ui/features/settings/key_recorder.dart';
import 'package:keytao/src/ui/shell.dart';

import 'keyboard_fixture.dart';

/// Every page, tab and dialog of the area at every width. An overflow throws.
void main() {
  for (final platform in [BridgePlatform.android, BridgePlatform.macOs]) {
    for (final width in [320.0, 390.0, 700.0, 1000.0, 1440.0]) {
      for (final scale in [1.0, 1.5, if (width == 320.0) 2.0]) {
        testWidgets('${platform.name} ${width.toInt()} text $scale', (
          tester,
        ) async {
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          final c = KeyboardController(platform);
          c.keyboards = [
            ...c.keyboards,
            KeyboardCalls.summary(
              c.keyboards[1],
              id: 'my.own',
              name: '一个名字特别特别长的自用键盘方案，写到第二行还没有写完',
              builtIn: false,
              current: false,
            ),
          ];
          void fine(String what) =>
              expect(tester.takeException(), isNull, reason: what);

          await openSections(tester, c, Size(width, 860));
          fine('sections');
          await press(tester, byKey('keyboard-library-more-button'));
          fine('library');
          await press(tester, byKey('keyboard-more-my.own'));
          fine('menu');
          await press(tester, entry('重命名'));
          fine('rename');
          await pressText(tester, '取消');
          await press(tester, button('返回'));

          final page = tester.element(
            find.byType(AppShell, skipOffstage: false),
          );
          unawaited(openKeyboardEditor(page, c, id: 'my.own'));
          await tester.pumpAndSettle();
          fine('editor');
          final tabs = find.byWidgetPredicate(
            (widget) =>
                widget.key == const ValueKey('inspector-tabs') &&
                widget is Segmented<KeyTab>,
          );
          for (final (tab, name) in const [
            (KeyTab.act, '动作'),
            (KeyTab.hold, '长按候选'),
            (KeyTab.more, '槽位助记'),
          ]) {
            // A wide page has the actions below the keyboard.
            if (tab == KeyTab.act && width >= 1000) {
              await press(tester, byKey('key-command-action'));
              fine(name);
              continue;
            }
            if (tabs.evaluate().isEmpty) {
              await press(tester, byKey('inspector-tabs'));
              await press(tester, entry(name));
            } else {
              await press(tester, segment('inspector-tabs', tab));
            }
            fine(name);
            if (tab == KeyTab.act) {
              await press(tester, byKey('key-command-action'));
            }
            if (tab == KeyTab.hold) await press(tester, byKey('alt-add'));
            if (tab == KeyTab.more) await press(tester, byKey('stack-add'));
            fine('$name open');
          }
          await press(tester, byKey('stack-custom-height'));
          fine('symbol height');
          await showHeader(tester);
          await press(tester, find.bySemanticsLabel('整体布局'));
          fine('layout');
          await press(tester, byKey('group-add'));
          fine('groups');
          await press(tester, byKey('keyboard-more'));
          await press(tester, entry('原始 JSON'));
          fine('JSON');
          await pressText(tester, '取消');
          await press(tester, button('返回'));
          fine('question');
          await pressText(tester, '放弃修改');

          unawaited(showMobileToolbarEditor(page, controller: c));
          await tester.pumpAndSettle();
          fine('toolbar');
          await press(tester, byKey('toolbar-edit-rime'));
          fine('toolbar button');
          await press(tester, button('返回'));

          c.pendingRecommendedKeyboards = c.keyboards.sublist(1, 4);
          c.selectPage(AppPage.input);
          await tester.pumpAndSettle();
          fine('recommended');
        });
      }
    }
  }
  testWidgets('the recorder fits', (tester) async {
    for (final width in [320.0, 1440.0]) {
      final c = KeyboardController(BridgePlatform.windows);
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await openApp(tester, c, Size(width, 700));
      unawaited(
        showEnglishSwitchKeyDialog(
          tester.element(find.byType(AppShell)),
          currentKey: 'Control+Alt+Shift+space',
          isMacOs: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await pressText(tester, '取消');
      await tester.pumpWidget(const SizedBox());
    }
  });
}
