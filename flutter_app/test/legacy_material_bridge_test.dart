// The bridge exists only for pages that still build flutter/material.dart
// widgets. Delete this file together with MaterialUiCompatibilityBridge.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' as legacy;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

const _platforms = {
  TargetPlatform.android: BridgePlatform.android,
  TargetPlatform.iOS: BridgePlatform.ios,
  TargetPlatform.macOS: BridgePlatform.macOs,
  TargetPlatform.windows: BridgePlatform.windows,
  TargetPlatform.linux: BridgePlatform.linux,
};

void main() {
  testWidgets(
    'the text menu of a legacy field is Chinese and follows the dark theme',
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
      final controller = TextEditingController(text: 'code');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        KeyTaoTheme(
          platform: _platforms[defaultTargetPlatform]!,
          scheme: UiColorSchemeDto.dark,
          home: legacy.Material(
            child: Center(child: legacy.TextField(controller: controller)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final text = tester.getTopLeft(find.byType(EditableText));
      final target = text + const Offset(8, 8);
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

      expect(tester.takeException(), isNull);
      final paste = find.text('粘贴');
      expect(paste, findsOneWidget);
      expect(
        legacy.Theme.of(tester.element(paste)).brightness,
        Brightness.dark,
      );
    },
    variant: TargetPlatformVariant(_platforms.keys.toSet()),
  );

  testWidgets('the bridge keeps the icon theme of the App', (tester) async {
    late BuildContext page;
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: Builder(
          builder: (context) {
            page = context;
            return const SizedBox();
          },
        ),
      ),
    );
    expect(
      IconTheme.of(page),
      const IconThemeData.fallback().merge(Theme.of(page).iconTheme),
    );
  });
}
