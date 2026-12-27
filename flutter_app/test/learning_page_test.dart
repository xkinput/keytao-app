import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/ui/components/components.dart' show DialogPane;
import 'package:keytao/src/ui/features/library/learning_page.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';
import 'words_fixture.dart';

class _LearningTestController extends ViewController {
  _LearningTestController([super.platform = BridgePlatform.macOs]);

  int fetchCalls = 0;
  int closed = 0;
  String code = 'wb';
  String? fetchNotice;
  Object? planFailure;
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
    if (planFailure case final failure?) throw failure;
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
          'primaryCode': code,
          'codes': [code],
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
      if (preedit.isNotEmpty) {
        preedit = preedit.substring(0, preedit.length - 1);
      }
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
  Future<void> learningCloseSession() async => closed++;

  @override
  Future<Map<String, dynamic>> fetchLearningSentences({
    bool refresh = false,
  }) async {
    fetchCalls++;
    if (fetchNotice case final notice?) {
      return {'sentences': const [], 'remoteLoaded': false, 'notice': notice};
    }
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

Future<void> _open(WidgetTester tester, _LearningTestController c) async {
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => showLearningPage(context, controller: c),
          child: const Text('打开'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

String? _activeWord(WidgetTester tester) => tester
    .widget<Text>(find.byKey(const ValueKey('learning-active-word')))
    .data;

void main() {
  testWidgets(
    'learning page checks every key, shows the candidates and goes on to the next word',
    (tester) async {
      useWideWindow(tester, const Size(960, 820));

      final c = _LearningTestController();
      await _open(tester, c);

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
      expect(find.textContaining('主'), findsOneWidget);
      expect(find.textContaining('输入 ~r'), findsOneWidget);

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
      expect(c.takePendingToast(), '已加载 1 条练习句子');
      expect(find.text('线上短句'), findsOneWidget);
      // No names from inside the App.
      expect(find.textContaining(RegExp('librime|keytao-next')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'learning page lays out code letter pills horizontally and fits mobile width without clipping',
    (tester) async {
      useWideWindow(tester, const Size(390, 844));

      final c = _LearningTestController();
      await _open(tester, c);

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

  for (final (size, scale, platform) in [
    for (final size in const [
      Size(320, 640),
      Size(390, 844),
      Size(700, 800),
      Size(1000, 700),
      Size(1440, 900),
    ])
      for (final scale in [1.0, 1.5])
        for (final platform in [BridgePlatform.android, BridgePlatform.windows])
          (size, scale, platform),
  ]) {
    testWidgets('fits ${size.width.toInt()} wide on ${platform.name} at '
        'text size $scale', (tester) async {
      useWideWindow(tester, size);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final c = _LearningTestController(platform);
      await _open(tester, c);
      expect(_activeWord(tester), '输入');
      // Keys that only a desktop keyboard has.
      final tab = find.byKey(const ValueKey('learning-key-tab'));
      expect(
        tab,
        size.width < 600 || platform == BridgePlatform.android
            ? findsNothing
            : findsOneWidget,
      );
      final v = find.byKey(const ValueKey('learning-key-v'));
      await tester.ensureVisible(v);
      await tester.pumpAndSettle();
      await tester.tap(v);
      await tester.pumpAndSettle();
      expect(find.textContaining('输入 ~r'), findsOneWidget);
      final custom = find.byKey(const ValueKey('learning-custom-sentence'));
      await tester.ensureVisible(custom);
      await tester.pumpAndSettle();
      await tester.tap(custom);
      await tester.pumpAndSettle();
      expect(find.byType(DialogPane), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a phone gets the whole keyboard when a code needs it', (
    tester,
  ) async {
    useWideWindow(tester, const Size(390, 844));
    await _open(
      tester,
      _LearningTestController(BridgePlatform.android)..code = 'w-',
    );
    expect(find.byKey(const ValueKey('learning-key--')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a key taken by a Chinese input method gives a warning', (
    tester,
  ) async {
    useWideWindow(tester, const Size(960, 820));
    final c = _LearningTestController();
    await _open(tester, c);
    final warning = find.textContaining('检测到中文输入法正在拦截按键');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV, character: '主');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
    await tester.pump();
    expect(warning, findsOneWidget);
    expect(c.preedit, isEmpty);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(warning, findsNothing);
    // The same key counts again in English.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.pumpAndSettle();
    expect(c.preedit, 'v');
  });

  testWidgets('on a phone, the IME warning line stays empty', (tester) async {
    useWideWindow(tester, const Size(390, 844));
    final c = _LearningTestController(BridgePlatform.android);
    await _open(tester, c);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV, character: '主');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
    await tester.pump();
    expect(find.textContaining('检测到中文输入法正在拦截按键'), findsNothing);
    expect(c.preedit, isEmpty);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  testWidgets('Space presses the button that has the focus', (tester) async {
    useWideWindow(tester, const Size(960, 820));
    final c = _LearningTestController();
    await _open(tester, c);
    final button = find.byKey(const ValueKey('learning-fetch-remote'));
    // Typing starts without a click; Tab leaves the keys for the buttons.
    while (!Focus.of(
      tester.element(find.descendant(of: button, matching: find.text('在线句库'))),
    ).hasPrimaryFocus) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(c.fetchCalls, 1);
    // The new sentence takes the keys again.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.pumpAndSettle();
    expect(c.preedit, 'v');
  });

  testWidgets('a failure is shown and the plan is made again', (tester) async {
    useWideWindow(tester, const Size(960, 820));
    final c = _LearningTestController()
      ..planFailure = StateError('词典损坏')
      ..fetchNotice = '暂未连接 keytao-next，已使用内置练习句子';
    await _open(tester, c);
    expect(find.textContaining('词典损坏'), findsOneWidget);
    c.planFailure = null;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(_activeWord(tester), '输入');

    await tester.tap(find.byKey(const ValueKey('learning-fetch-remote')));
    await tester.pumpAndSettle();
    expect(find.text('暂未连接在线句库，已使用内置练习句子'), findsOneWidget);
  });

  testWidgets('a sentence of one\'s own is practised, and leaving ends the '
      'session', (tester) async {
    useWideWindow(tester, const Size(960, 820));
    final c = _LearningTestController();
    await _open(tester, c);
    await tester.tap(find.byKey(const ValueKey('learning-custom-sentence')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '春风吹过');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('放弃未保存的修改？'), findsOneWidget);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始练习'));
    await tester.pumpAndSettle();
    expect(find.text('自定义句子'), findsOneWidget);

    expect(c.closed, 0);
    goToPage(c, AppPage.input);
    await tester.pumpAndSettle();
    expect(c.closed, 1);
    expect(tester.takeException(), isNull);
  });
}
