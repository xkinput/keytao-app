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
import 'package:keytao/src/ui/features/keyboard/switch_key_dialogs.dart';
import 'package:keytao/src/ui/features/keyboard/toolbar_editor.dart';
import 'package:keytao/src/ui/shell_frame.dart';

import '../keyboard_fixture.dart';
import 'shots.dart';

class _Shots extends ShotController with KeyboardCalls {
  _Shots(super.platform) {
    keyboards = [
      ...keyboards,
      KeyboardCalls.summary(
        keyboards.first,
        id: 'my.wide',
        name: '标准 26 键（自定义）',
        builtIn: false,
        current: false,
      ),
    ];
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

  Future<_Shots> toolbar() async {
    final c = _Shots(tablet);
    await s.open(c, page: AppPage.skin);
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

  final advice = await open(tablet);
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
  await press(find.text('创建'));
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
    await s.tap(key('key-command-action'));
  }
  await s.shoot('editor-action');
  s.scroll.jumpTo(0);
  await s.settle();
  await press(find.text('整体布局'));
  await s.shoot('editor-board');
  await s.shootFull('editor-board-full');

  await edit('keytao.qwerty26', (c) {
    // The document of the core always has them.
    final layout =
        jsonDecode(c.keyboards.first.previewLayoutJson) as Map<String, dynamic>;
    c.documents['keytao.qwerty26'] = jsonEncode({
      ...layout,
      'asciiRows': layout['rows'],
    });
  });
  await press(find.text('英文'));
  await press(key('keyboard-editable-key-3-1'));
  await tab('长按候选');
  await s.shoot('editor-english-hold');
  await s.tap(key('alt-row-1'));
  await s.shootFull('editor-hold');

  await edit('keytao.lssp_3x5');
  await tab('槽位助记');
  await s.shootFull('editor-slots');

  final waiting = Completer<void>();
  await edit('keytao.qwerty26', (c) => c.gate = waiting.future);
  await s.shoot('editor-loading');
  waiting.complete();
  await s.settle();
  await edit('keytao.qwerty26', (c) => c.failure = '无法读取键盘文件');
  await s.shoot('editor-failed');

  // The toolbar editor.
  final bar = await toolbar();
  await s.shoot('toolbar');
  await s.shootFull('toolbar-full');
  if (s.phone) {
    await s.tap(key('toolbar-add'));
    await s.shoot('toolbar-add');
    await press(key('toolbar-add-custom'));
  } else {
    await s.tap(key('toolbar-add-custom'));
  }
  await s.shootFull('toolbar-open');
  bar.failure = '无法写入工具栏设置';
  s.scroll.jumpTo(0);
  await s.settle();
  await press(key('toolbar-save-button'));
  await s.shoot('toolbar-failed');
  await s.tap(key('toolbar-reset-default'));
  await s.shoot('toolbar-reset');
  await press(find.text('取消'));
  await s.tester.binding.handlePopRoute();
  await s.shoot('toolbar-unsaved');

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
