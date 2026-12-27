import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/platform/window_actions.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/menus.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

Future<void> _sendChord(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
  LogicalKeyboardKey key,
) async {
  await tester.sendKeyDownEvent(modifier);
  try {
    await tester.sendKeyDownEvent(key);
    await tester.sendKeyUpEvent(key);
  } finally {
    await tester.sendKeyUpEvent(modifier);
  }
  await tester.pump();
}

void main() {
  testWidgets('Ctrl+W closes window on Windows and Linux across focus states', (
    tester,
  ) async {
    for (final platform in const [
      BridgePlatform.windows,
      BridgePlatform.linux,
    ]) {
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowActionChannel,
        (call) async {
          calls.add(call.method);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowActionChannel,
          null,
        ),
      );

      late BuildContext homeContext;
      await tester.pumpWidget(
        KeyTaoTheme(
          key: ValueKey(platform),
          platform: platform,
          home: AppMenus(
            platform: platform,
            child: Builder(
              builder: (context) {
                homeContext = context;
                return const Scaffold(body: TextField());
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Default autofocused page responds to Ctrl+W and ignores Cmd+W.
      await _sendChord(
        tester,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.keyW,
      );
      expect(calls, isEmpty);

      await _sendChord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyW,
      );
      expect(calls, ['closeWindow']);

      // Focused text field still allows Ctrl+W to close the window.
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await _sendChord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyW,
      );
      expect(calls, ['closeWindow', 'closeWindow']);

      // Open modal dialog on the Navigator overlay still responds to Ctrl+W.
      showFDialog<void>(
        context: homeContext,
        builder: (context, _, _) => const Center(child: Text('Dialog')),
      );
      await tester.pumpAndSettle();
      await _sendChord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyW,
      );
      expect(calls, ['closeWindow', 'closeWindow', 'closeWindow']);
    }
  });

  testWidgets('Cmd+W closes window on macOS via menu item and shortcut', (
    tester,
  ) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowActionChannel,
      (call) async {
        calls.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowActionChannel,
        null,
      ),
    );

    await tester.pumpWidget(
      const KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: AppMenus(
          platform: BridgePlatform.macOs,
          child: Scaffold(body: Focus(autofocus: true, child: SizedBox())),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final windowMenu = tester
        .widget<PlatformMenuBar>(find.byType(PlatformMenuBar))
        .menus
        .whereType<PlatformMenu>()
        .singleWhere((menu) => menu.label == '窗口');
    final closeItem = windowMenu.menus
        .expand(
          (item) => item is PlatformMenuItemGroup ? item.members : [item],
        )
        .whereType<PlatformMenuItem>()
        .singleWhere((item) => item.label == '关闭窗口');
    final activator = closeItem.shortcut as SingleActivator;
    expect(activator.trigger, LogicalKeyboardKey.keyW);
    expect(activator.meta, isTrue);
    expect(activator.control, isFalse);
    expect(activator.includeRepeats, isFalse);

    closeItem.onSelected!();
    await tester.pump();
    expect(calls, ['closeWindow']);

    // Ctrl+W on macOS does not close the window; Cmd+W does.
    await _sendChord(
      tester,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.keyW,
    );
    expect(calls, ['closeWindow']);

    await _sendChord(
      tester,
      LogicalKeyboardKey.metaLeft,
      LogicalKeyboardKey.keyW,
    );
    expect(calls, ['closeWindow', 'closeWindow']);
  });

  testWidgets('standalone window without AppMenus still supports close shortcut', (
    tester,
  ) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowActionChannel,
      (call) async {
        calls.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowActionChannel,
        null,
      ),
    );

    await tester.pumpWidget(
      const KeyTaoTheme(
        platform: BridgePlatform.linux,
        home: Scaffold(body: Center(child: Text('词条工具'))),
      ),
    );
    await tester.pumpAndSettle();

    await _sendChord(
      tester,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.keyW,
    );
    expect(calls, ['closeWindow']);
  });

  testWidgets('descendant key recorder can consume Ctrl+W without closing', (
    tester,
  ) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowActionChannel,
      (call) async {
        calls.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowActionChannel,
        null,
      ),
    );

    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.windows,
        home: Scaffold(
          body: Focus(
            autofocus: true,
            onKeyEvent: (_, _) => KeyEventResult.handled,
            child: const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await _sendChord(
      tester,
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.keyW,
    );
    expect(calls, isEmpty);
  });

  testWidgets('mobile platforms ignore Cmd+W and Ctrl+W close shortcuts', (
    tester,
  ) async {
    for (final platform in const [BridgePlatform.android, BridgePlatform.ios]) {
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowActionChannel,
        (call) async {
          calls.add(call.method);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          windowActionChannel,
          null,
        ),
      );

      await tester.pumpWidget(
        KeyTaoTheme(
          key: ValueKey(platform),
          platform: platform,
          home: AppMenus(
            platform: platform,
            child: const Scaffold(body: SizedBox()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _sendChord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyW,
      );
      await _sendChord(
        tester,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.keyW,
      );
      expect(calls, isEmpty);
    }
  });
}
