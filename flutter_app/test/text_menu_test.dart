import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTheme;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart' show AppTextField;
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

const _platforms = {
  TargetPlatform.android: BridgePlatform.android,
  TargetPlatform.iOS: BridgePlatform.ios,
  TargetPlatform.macOS: BridgePlatform.macOs,
  TargetPlatform.windows: BridgePlatform.windows,
  TargetPlatform.linux: BridgePlatform.linux,
};

Future<void> _openTextMenu(WidgetTester tester, Offset target) async {
  switch (defaultTargetPlatform) {
    case TargetPlatform.android || TargetPlatform.iOS:
      await tester.longPressAt(target);
    default:
      await tester.tapAt(
        target,
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'text menu of AppTextField and SelectionArea is Chinese and follows light and dark on all platforms',
    (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
          'Clipboard.hasStrings' => {'value': true},
          'Clipboard.getData' => {'text': 'KEYTAO'},
          _ => null,
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final platform = _platforms[defaultTargetPlatform]!;

      for (final (scheme, expected) in const [
        (UiColorSchemeDto.light, Brightness.light),
        (UiColorSchemeDto.dark, Brightness.dark),
      ]) {
        final controller = TextEditingController(text: 'keytao');
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: platform,
            scheme: scheme,
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 240,
                  child: AppTextField(
                    label: '输入',
                    controller: controller,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final editable = tester.getTopLeft(find.byType(EditableText));
        await _openTextMenu(tester, editable + const Offset(8, 8));
        expect(tester.takeException(), isNull);
        final paste = find.text('粘贴');
        expect(paste, findsOneWidget);
        final pasteCtx = tester.element(paste);
        expect(Theme.of(pasteCtx).brightness, expected);
        expect(CupertinoTheme.brightnessOf(pasteCtx), expected);

        await tester.pumpWidget(
          KeyTaoTheme(
            platform: platform,
            scheme: scheme,
            home: const Scaffold(
              body: Center(
                child: SelectionArea(child: Text('KeyTao')),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final selectable = tester.getCenter(find.text('KeyTao'));
        await _openTextMenu(tester, selectable);
        expect(tester.takeException(), isNull);
        final menu = find.text('复制').evaluate().isNotEmpty
            ? find.text('复制')
            : find.text('全选');
        expect(menu, findsOneWidget);
        final menuCtx = tester.element(menu);
        expect(Theme.of(menuCtx).brightness, expected);
        expect(CupertinoTheme.brightnessOf(menuCtx), expected);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    },
    variant: TargetPlatformVariant(_platforms.keys.toSet()),
  );
}
