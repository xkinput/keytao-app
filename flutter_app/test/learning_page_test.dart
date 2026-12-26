import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/input_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

class _LearningTestController extends ViewController {
  _LearningTestController() : super(BridgePlatform.macOs);

  int fetchCalls = 0;
  String preedit = '';

  @override
  Future<Map<String, dynamic>> learningRuntimeInfo() async => {
    'activeSchemaId': 'keytao',
    'activeSchemaName': '键道6',
    'schemas': [
      {'id': 'keytao', 'name': '键道6'},
      {'id': 'rime_ice', 'name': '雾凇拼音'},
    ],
  };

  @override
  Future<Map<String, dynamic>> planLearningSentence(
    String text, {
    String? schemeKey,
  }) async {
    return {
      'schemeKey': schemeKey ?? 'keytao',
      'schemaId': schemeKey ?? 'keytao',
      'schemaName': schemeKey == 'rime_ice' ? '雾凇拼音' : '键道6',
      'librimeVerified': true,
      'text': text,
      'segments': [
        {
          'text': '输入',
          'learnable': true,
          'primaryCode': 'vr',
          'codes': ['vr', 'vruo'],
          'isPhrase': true,
          'missing': false,
          'autoCommit': false,
          'candidateIndex': 0,
        },
        {
          'text': '，',
          'learnable': false,
          'primaryCode': '',
          'codes': const <String>[],
          'isPhrase': false,
          'missing': false,
          'autoCommit': false,
          'candidateIndex': 0,
        },
        {
          'text': '稳步',
          'learnable': true,
          'primaryCode': 'wb',
          'codes': ['wb'],
          'isPhrase': true,
          'missing': false,
          'autoCommit': false,
          'candidateIndex': 0,
        },
      ],
      'totalKeys': 4,
      'totalWords': 2,
      'matchedWords': 2,
    };
  }

  @override
  Future<Map<String, dynamic>> learningProcessKey(
    int keycode, {
    String? schemaId,
    int mask = 0,
  }) async {
    if (keycode == 0xff08) {
      if (preedit.isNotEmpty) preedit = preedit.substring(0, preedit.length - 1);
    } else if (keycode >= 32 && keycode < 127) {
      preedit += String.fromCharCode(keycode);
    }
    return {
      'available': true,
      'schemaId': schemaId ?? 'keytao',
      'schemaName': '键道6',
      'preedit': preedit,
      'rawInput': preedit,
      'committed': null,
      'candidates': preedit == 'v'
          ? [
              {'label': '1', 'text': '主', 'comment': ''},
              {'label': '2', 'text': '输入', 'comment': '~r'},
            ]
          : const [],
      'accepted': true,
      'selectKeys': '1234567890',
    };
  }

  @override
  Future<Map<String, dynamic>> learningResetSession({String? schemaId}) async {
    preedit = '';
    return {
      'available': true,
      'schemaId': schemaId ?? 'keytao',
      'schemaName': '键道6',
      'preedit': '',
      'rawInput': '',
      'committed': null,
      'candidates': const [],
      'accepted': true,
      'selectKeys': '1234567890',
    };
  }

  @override
  Future<void> learningCloseSession() async {}

  @override
  Future<Map<String, dynamic>> fetchLearningSentences({
    bool refresh = false,
  }) async {
    fetchCalls++;
    return {
      'sentences': [
        {
          'id': 'keytao-next:1',
          'title': '线上短句',
          'text': '输入，稳步',
          'source': 'keytao-next',
        },
      ],
      'remoteLoaded': true,
      'notice': '已从 keytao-next 加载 1 条练习句子',
    };
  }
}

Widget _app(Widget child) => KeyTaoTheme(
  platform: BridgePlatform.macOs,
  home: FScaffold(child: child),
);

void main() {
  testWidgets(
    'learning page shows 5-item bright-to-dim ruby strip, English banner, librime bar, and auto-advances',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(960, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _LearningTestController();
      await tester.pumpWidget(_app(InputPage(controller: c)));
      await tester.pumpAndSettle();

      final openBtn = find.byKey(const ValueKey('open-learning-page'));
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('learning-page')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('learning-english-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('learning-rime-bar')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('learning-main-keyboard')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('learning-active-word')))
            .data,
        '输入',
      );
      expect(find.textContaining('下一步按 V'), findsOneWidget);

      // Wrong key flashes red and keeps waiting on V.
      await tester.tap(find.byKey(const ValueKey('learning-key-a')));
      await tester.pump();
      expect(find.text('按键偏了，请按 V'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 420));

      // Tap V -> librime shows live candidate associations.
      await tester.tap(find.byKey(const ValueKey('learning-key-v')));
      await tester.pump();
      expect(find.text('主'), findsOneWidget);

      // Tap R -> completes phrase "输入" and auto-scrolls to "稳步"!
      await tester.tap(find.byKey(const ValueKey('learning-key-r')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('learning-active-word')))
            .data,
        '稳步',
      );

      // Physical hardware keys W then B complete the sentence!
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyW);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyW);
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyB);
      await tester.pump();
      expect(
        find.byKey(const ValueKey('learning-completed-card')),
        findsOneWidget,
      );

      // Remote fetch from keytao-next loads fresh sentence list.
      await tester.tap(find.byKey(const ValueKey('learning-fetch-remote')));
      await tester.pumpAndSettle();
      expect(c.fetchCalls, 1);
      expect(find.text('已从 keytao-next 加载 1 条练习句子'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'learning page lays out code letter pills horizontally and fits mobile width without clipping',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final c = _LearningTestController();
      await tester.pumpWidget(_app(InputPage(controller: c)));
      await tester.pumpAndSettle();

      final openBtn = find.byKey(const ValueKey('open-learning-page'));
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();

      final firstPill = tester.getRect(
        find.byKey(const ValueKey('learning-active-code-pill-0')),
      );
      final secondPill = tester.getRect(
        find.byKey(const ValueKey('learning-active-code-pill-1')),
      );
      // Both code letter pills sit side-by-side on the same horizontal row.
      expect((firstPill.top - secondPill.top).abs(), lessThan(1.0));
      expect(secondPill.left, greaterThan(firstPill.right - 0.1));

      // Header actions fit cleanly within mobile viewport without overflowing right edge.
      final randomBtn = tester.getRect(
        find.byKey(const ValueKey('learning-random-sentence')),
      );
      final remoteBtn = tester.getRect(
        find.byKey(const ValueKey('learning-fetch-remote')),
      );
      final customBtn = tester.getRect(
        find.byKey(const ValueKey('learning-custom-sentence')),
      );
      final restartBtn = tester.getRect(
        find.byKey(const ValueKey('learning-restart')),
      );
      expect(randomBtn.right, lessThanOrEqualTo(390));
      expect(remoteBtn.right, lessThanOrEqualTo(390));
      expect(customBtn.right, lessThanOrEqualTo(390));
      expect(restartBtn.right, lessThanOrEqualTo(390));
      expect(tester.takeException(), isNull);
    },
  );
}
