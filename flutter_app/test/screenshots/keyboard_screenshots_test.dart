import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_editor.dart';
import 'package:keytao/src/ui/features/keyboard/keyboard_section.dart';
import 'package:keytao/src/ui/features/keyboard/recommended_keyboard_dialog.dart';
import 'package:keytao/src/ui/features/keyboard/toolbar_buttons.dart';
import 'package:keytao/src/ui/features/keyboard/toolbar_editor.dart';
import 'package:keytao/src/ui/features/settings/key_recorder.dart';
import 'package:keytao/src/ui/shell_frame.dart';

import '../keyboard_fixture.dart';
import 'shots.dart';

class _Shots extends ShotController with KeyboardCalls {
  _Shots(super.platform) {
    final base30 = keyboards.firstWhere(
      (keyboard) => keyboard.id == 'keytao.keytao30',
    );
    final customLayout =
        jsonDecode(base30.previewLayoutJson) as Map<String, dynamic>;
    final customRows = (customLayout['rows'] as List)
        .map(
          (r) => (r as List)
              .map((k) => Map<String, dynamic>.from(k as Map))
              .toList(),
        )
        .toList();
    for (final k in customRows[3]) {
      if (k['label'] == '空格') {
        k['weight'] = 4.25;
        k['swipeUp'] = const {'type': 'panel', 'value': 'clipboard'};
      } else if (k['label'] == '↵') {
        k['weight'] = 1.0;
      }
    }
    customLayout['rows'] = customRows;
    final custom30 = KeyboardSummaryDto(
      id: 'my.wide',
      name: '键道6 分号键盘（自定义）',
      description: base30.description,
      builtIn: false,
      current: false,
      hasMnemonics: base30.hasMnemonics,
      recommendedSchemas: base30.recommendedSchemas,
      previewLayoutJson: jsonEncode(customLayout),
    );
    keyboards = [...keyboards, custom30];
    // The document of the core always has the other rows.
    for (final keyboard in keyboards) {
      final layout =
          jsonDecode(keyboard.previewLayoutJson) as Map<String, dynamic>;
      if (keyboard.id == 'keytao.keytao30') {
        layout['description'] = '键道 30 键布局，含分号与斜杠编码键和常用编辑滑键';
        layout['recommendedSchemas'] = const [
          'keytao',
          'keytao-dz',
          'keytao-bj',
          'keytao-yjl',
          'keytao-cx',
          'xmjd6',
          'txjx',
          'snow_jiandao',
        ];
        if (layout['keyGroups'] case final Map groups) {
          layout['keyGroups'] = {
            if (groups.containsKey('stroke')) 'stroke': groups['stroke'],
            if (groups.containsKey('guide')) 'guide': groups['guide'],
            for (final entry in groups.entries)
              if (entry.key != 'stroke' && entry.key != 'guide')
                entry.key: entry.value,
          };
        }
      }
      if (keyboard.id == 'keytao.keytao26') {
        final rows = (layout['rows'] as List)
            .map((r) => (r as List).map((k) => Map<String, dynamic>.from(k as Map)).toList())
            .toList();
        final comma = rows[3][1];
        comma['alternates'] = [
          for (final ch in const ['！', '？', '；', '：'])
            {'label': ch, 'action': {'type': 'directInput', 'value': ch}},
        ];
        comma.remove('asciiLongPress');
        comma.remove('asciiAlternates');
        layout['rows'] = rows;
      }
      documents[keyboard.id] = jsonEncode({
        ...layout,
        'asciiRows': layout['rows'],
        ...keyboardLayers,
      });
    }
    mobileKeySounds = MobileKeySoundSettingsDto(
      enabled: true,
      volume: 60,
      profile: 'mechanical_blue',
      customSpace: 'wood.wav',
      library_: [
        KeySoundLibraryItemDto(
          filename: 'wood.wav',
          name: '木鱼.wav',
          sizeBytes: BigInt.from(24576),
        ),
      ],
      soundsDir: '',
      message: '',
    );
  }
}

void main() => shots((s) async {
  final tablet = s.phone ? s.platform : BridgePlatform.android;
  BuildContext context() => s.tester.element(find.byType(PageScaffold).last);
  Finder key(String name) => find.byKey(ValueKey(name));
  Future<void> press(Finder finder) async {
    // A segment holds its text twice, to keep its width.
    await s.tester.tap(finder.first);
    await s.settle();
  }

  /// The sections of this area alone, inside the App.
  Future<_Shots> open([
    BridgePlatform? platform,
    void Function(_Shots c)? prepare,
  ]) async {
    final c = _Shots(platform ?? s.platform);
    prepare?.call(c);
    await s.open(c, page: AppPage.skin);
    unawaited(
      openSubPage(
        context(),
        c,
        (_) => PageScaffold(
          title: '皮肤与键盘',
          children: [
            KeyboardSection(controller: c),
            if (c.isMobile) FeedbackSection(controller: c),
          ],
        ),
      ),
    );
    await s.settle();
    return c;
  }

  Future<_Shots> edit(String id, [void Function(_Shots c)? prepare]) async {
    final c = _Shots(s.platform);
    prepare?.call(c);
    await s.open(c, page: AppPage.skin);
    unawaited(openKeyboardEditor(context(), c, id: id));
    await s.settle();
    return c;
  }

  Future<_Shots> toolbar([void Function(_Shots c)? prepare]) async {
    final c = _Shots(s.platform);
    prepare?.call(c);
    await s.open(c, page: AppPage.settings);
    unawaited(showMobileToolbarEditor(context(), controller: c));
    await s.settle();
    return c;
  }

  // The sections of the skin page.
  await open();
  await s.shoot('keyboard');
  await s.shootFull('keyboard-full');
  if (s.phone) {
    await s.tap(key('mobile-keyboard-reset'));
    await s.shoot('keyboard-reset');
  } else {
    await open(tablet);
    await s.shootFull('keyboard-tablet');
  }
  await open(tablet);
  await s.tap(key('mobile-sound-pick-space'));
  await s.shoot('sound-pick');
  await open(tablet, (c) => c.keyboards = []);
  await s.shoot('keyboard-loading');

  // 键盘方案.
  final library = await open();
  await s.tap(key('keyboard-library-more-button'));
  await s.shoot('keyboards');
  await s.shootFull('keyboards-full');
  await s.tap(key('keyboard-more-my.wide'));
  await s.shoot('keyboards-more');
  await press(find.text('重命名'));
  await s.shoot('keyboards-rename');
  await press(find.text('取消'));
  await s.tap(key('keyboard-more-my.wide'));
  await press(find.text('删除'));
  await s.shoot('keyboards-delete');
  await press(find.text('取消'));
  library.exportNeedsFile = true;
  await s.tap(key('keyboard-more-my.wide'));
  await press(find.text('复制分享串'));
  await s.shoot('keyboards-share');
  await press(find.text('取消'));
  final messenger = s.tester.binding.defaultBinaryMessenger;
  String? clipboard;
  messenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async => call.method == 'Clipboard.getData' && clipboard != null
        ? {'text': clipboard}
        : null,
  );
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  Future<void> paste() async {
    s.scroll.jumpTo(0);
    await s.settle();
    await press(key('keyboard-import-button'));
    await press(find.text('粘贴导入'));
  }

  s.scroll.jumpTo(0);
  await s.settle();
  await press(key('keyboard-import-button'));
  await s.shoot('keyboards-import');
  await press(find.text('粘贴导入'));
  await s.shoot('keyboards-error');
  clipboard = 'text';
  library.failure = '键盘配置文件超过 384 KiB 上限';
  await paste();
  await s.shoot('keyboards-big');
  library.failure = null;
  library.importPreview = KeyboardCalls.importOf(
    library.keyboards.last,
    conflict: true,
  );
  await paste();
  await s.shoot('keyboards-conflict');
  library.importWarnings = const ['第 2 行：未知的指令 foo 已忽略'];
  await press(find.text('另存为副本'));
  await s.shoot('keyboards-warning');
  library.importPreview = null;
  final gate = Completer<void>();
  library.gate = gate.future;
  await paste();
  await s.shoot('keyboards-importing');
  gate.complete();
  await s.settle();
  await open(null, (c) => c.keyboards = []);
  await s.tap(key('keyboard-library-more-button'));
  await s.shoot('keyboards-loading');

  final advice = await open();
  unawaited(
    showRecommendedKeyboardDialog(
      context(),
      advice,
      advice.recommendedKeyboards,
    ),
  );
  await s.shoot('recommended');

  // The editor.
  await edit('keytao.keytao26');
  await s.shoot('editor');
  await s.shootFull('editor-full');
  await press(key('keyboard-layer-menu'));
  await s.shoot('editor-layers');
  await press(find.text('新建层'));
  await s.shoot('editor-layer');
  await press(find.text('取消'));
  await s.tap(key('keyboard-more'));
  await s.shoot('editor-more');
  await press(find.text('原始 JSON'));
  await s.shoot('editor-json');
  await press(find.text('取消'));
  if (s.phone) {
    await press(key('key-tools'));
    await s.shoot('editor-key-tools');
    await press(find.text('删本行'));
  } else if (s.device.startsWith('medium')) {
    await press(key('key-tools'));
    await press(find.text('删本行'));
  } else {
    await s.tap(key('key-tool-row-delete'));
  }
  await s.shoot('editor-row');
  await press(find.text('删本行').last);
  await s.shoot('editor-dirty');
  await s.tester.binding.handlePopRoute();
  await s.shoot('editor-unsaved');

  Future<void> tab(String label) => s.tap(
    find
        .descendant(
          of: key('keyboard-key-inspector'),
          matching: find.text(label),
        )
        .first,
  );

  await edit('keytao.keytao30');
  await press(key('keyboard-editable-key-1-1'));
  if (s.device.startsWith('desktop')) {
    await s.tap(key('key-command-swipeUp'));
  } else {
    await tab('动作');
    await s.shootFull('editor-actions');
    await s.tap(key('key-command-swipeUp'));
  }
  await s.shoot('editor-action');
  s.scroll.jumpTo(0);
  await s.settle();
  await press(find.text('整体布局'));
  await s.shoot('editor-board');
  await s.shootFull('editor-board-full');

  await edit('keytao.keytao26');
  await press(key('keyboard-editable-key-3-1'));
  await tab('长按候选');
  await s.tap(key('alt-row-1'));
  await s.shootFull('editor-alternates');
  await edit('keytao.keytao26');
  await press(find.text('英文'));
  await press(key('keyboard-editable-key-3-1'));
  await s.shootFull('editor-english');
  await edit('keytao.keytao26');
  await press(key('keyboard-layer-menu'));
  await press(find.text('数字层'));
  await press(key('keyboard-editable-key-1-1'));
  await s.shootFull('editor-numbers');
  await edit('keytao.keytao26');
  if (key('keyboard-look-menu').evaluate().isEmpty) {
    await press(find.bySemanticsLabel('助记'));
  } else {
    await press(key('keyboard-look-menu'));
    await s.shoot('editor-options');
    await press(find.text('助记'));
  }
  await press(key('keyboard-editable-key-0-7'));
  await tab('槽位助记');
  await s.shootFull('editor-mnemonic');

  await edit('keytao.lssp_3x5');
  await press(key('keyboard-editable-key-1-1'));
  await tab('槽位助记');
  await s.shootFull('editor-slots');

  final waiting = Completer<void>();
  await edit('keytao.keytao26', (c) => c.gate = waiting.future);
  await s.shoot('editor-loading');
  waiting.complete();
  await s.settle();
  await edit('keytao.qwerty26', (c) => c.failure = '无法读取键盘文件');
  await s.shoot('editor-failed');

  // The toolbar editor: the default one, and one with three buttons more.
  await toolbar();
  await s.shoot('toolbar');
  await s.shootFull('toolbar-full');
  await s.tap(key('toolbar-edit-emoji'));
  await s.shootFull('toolbar-builtin');
  Future<_Shots> mine() async {
    final buttons = defaultMobileToolbarButtons();
    for (final button in buttons) {
      if (button['id'] == 'emoji') button['enabled'] = false;
    }
    for (final id in const ['undo', 'forward_delete', 'paste']) {
      final preset = toolbarPresets(buttons).firstWhere((p) => p.id == id);
      buttons.add(presetButton(preset));
    }
    buttons.last['longPress'] = {'type': 'panel', 'value': 'clipboard'};
    final c = await toolbar((c) => c.mobileToolbarButtons = buttons);
    // An edit and back: what is there still has to be saved.
    await s.tap(key('toolbar-toggle-rime'));
    await s.tap(key('toolbar-toggle-rime'));
    s.scroll.jumpTo(0);
    await s.settle();
    return c;
  }

  final bar = await mine();
  await s.shootFull('toolbar-edited');
  await s.tap(key('toolbar-reset-default'));
  await s.shoot('toolbar-reset');
  await press(find.text('取消'));
  await s.tester.binding.handlePopRoute();
  await s.shoot('toolbar-unsaved');
  await press(find.text('取消').hitTestable());
  if (s.phone) {
    await s.tap(key('toolbar-add'));
    await s.shoot('toolbar-add');
    await s.tester.binding.handlePopRoute();
    await s.settle();
  }
  bar.failure = '保存候选工具栏失败';
  s.scroll.jumpTo(0);
  await s.settle();
  await press(key('toolbar-save-button'));
  await s.shoot('toolbar-failed');
  await mine();
  await s.tap(key('toolbar-edit-paste'));
  await s.shootFull('toolbar-open');
  await mine();
  await s.tap(key('toolbar-edit-undo'));
  await s.tap(key('toolbar-delete-undo'));
  await s.shoot('toolbar-remove');

  if (!s.phone) {
    await open();
    unawaited(
      showEnglishSwitchKeyDialog(
        context(),
        currentKey: 'schema',
        isMacOs: true,
        schemaKeys: const ['Shift_L'],
      ),
    );
    await s.shoot('recorder');
    await s.tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await s.shoot('recorder-error');
    await s.tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await s.tester.sendKeyEvent(LogicalKeyboardKey.space);
    await s.tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await s.shoot('recorder-done');
  }
});
