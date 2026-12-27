import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/logs_page.dart';
import 'package:keytao/src/ui/features/onboarding/onboarding_page.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'view_fixture.dart';

Future<void> _loadRealFonts() async {
  final manifest =
      jsonDecode(await rootBundle.loadString('FontManifest.json')) as List;
  for (final entry in manifest) {
    final family = entry['family'] as String;
    final loader = FontLoader(family);
    for (final font in entry['fonts'] as List) {
      loader.addFont(rootBundle.load(font['asset'] as String));
    }
    await loader.load();
  }
  const system = '/System/Library/Fonts';
  Future<void> loadIfExists(String family, List<String> paths) async {
    for (final path in paths) {
      final file = File(path);
      if (file.existsSync()) {
        final bytes = await file.readAsBytes();
        final loader = FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(bytes)));
        await loader.load();
        return;
      }
    }
  }

  for (final family in const ['.AppleSystemUIFont', 'CupertinoSystemText']) {
    await loadIfExists(family, const ['$system/SFNS.ttf']);
  }
  for (final family in const [
    'PingFang SC',
    'Microsoft YaHei',
    'Noto Sans CJK SC',
  ]) {
    await loadIfExists(family, const [
      '$system/PingFang.ttc',
      '$system/Hiragino Sans GB.ttc',
    ]);
  }
}

String _unevenLine(int i) => switch (i % 3) {
  0 =>
    '[DEPLOY ERROR] 键道6：无法读取 /Users/rea/Library/Rime/keytao/jdbx.extended.dict.yaml，请检查文件权限后重试；词典未更新，仍使用上一次部署的版本 (#$i)',
  1 =>
    '[KEPT] User-modified file: /Users/rea/Library/Rime/default.custom.yaml (#$i)',
  _ => '[09:40:00] [INSTALL] line $i',
};

String _longErrorLine(int i) =>
    '[DEPLOY ERROR] 键道6：无法读取 /Users/rea/Library/Rime/keytao/jdbx.extended.dict.yaml，请检查文件权限后重试；词典未更新，仍使用上一次部署的版本 (#$i)';

ViewController _makeController(List<String> logs) {
  final c = ViewController(BridgePlatform.macOs)
    ..local = const LocalSchemaDto(
      installed: false,
      deployed: false,
      schemas: [],
    )
    ..operationLogs.clear()
    ..operationLogs.addAll(logs);
  c.macosIme = const MacosImeStatusDto(
    installed: true,
    appPath: '/Library/Input Methods/KeyTao.app',
    message: '',
  );
  return c;
}

Future<void> _openLogsDialog(
  WidgetTester tester,
  ViewController c,
  Size size,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    KeyTaoTheme(
      platform: c.info.platform,
      home: ListenableBuilder(
        listenable: c,
        builder: (_, _) => OnboardingPage(controller: c, onFinished: () {}),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final button = find.text('日志 (${c.operationLogs.length})');
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

void _expectVisibleInDialog(WidgetTester tester, Finder item) {
  expect(item, findsOneWidget);
  final outerScroll = tester.state<ScrollableState>(
    find
        .descendant(
          of: find.byType(DialogPane),
          matching: find.byType(Scrollable),
        )
        .first,
  );
  // DialogPane's outer scroll view must not overflow or hide the inner log view.
  expect(outerScroll.position.maxScrollExtent, 0.0);

  final viewport = tester.getRect(
    find.descendant(
      of: find.byType(DialogPane),
      matching: find.byType(CustomScrollView),
    ),
  );
  final rect = tester.getRect(item);
  expect(
    rect.top,
    greaterThanOrEqualTo(viewport.top - 0.5),
    reason: 'item top ${rect.top} is above viewport top ${viewport.top}',
  );
  expect(
    rect.bottom,
    lessThanOrEqualTo(viewport.bottom + 0.5),
    reason:
        'item bottom ${rect.bottom} is below viewport bottom ${viewport.bottom}',
  );
}

void main() {
  setUpAll(_loadRealFonts);

  const viewports = [
    ('720x520', Size(720, 520)),
    ('900x680', Size(900, 680)),
    ('390x844', Size(390, 844)),
  ];

  const counts = [1, 2, 7, 9, 11, 12, 13, 50, 5000];

  for (final (label, size) in viewports) {
    final variant = TargetPlatformVariant.only(TargetPlatform.macOS);

    testWidgets(
      'opens at newest line across counts 1..5000 with uneven 1-3 row lines at $label',
      (tester) async {
        for (final count in counts) {
          final logs = List.generate(count, _unevenLine);
          final c = _makeController(logs);
          addTearDown(c.dispose);
          await _openLogsDialog(tester, c, size);

          // The lines have 1 to 3 rows.
          if (count == 7) {
            double height(int i) => tester.getSize(find.text(logs[i])).height;
            expect(height(6), greaterThan(height(5) * 2.5));
          }
          final logList = find.descendant(
            of: find.byType(DialogPane),
            matching: find.byType(CustomScrollView),
          );
          expect(logList, findsOneWidget, reason: '$label count=$count');

          // Newest line is fully visible at open.
          _expectVisibleInDialog(tester, find.text(logs.last));

          if (count <= 2) {
            // Few lines stand at the top and keep the dialog compact.
            final viewport = tester.getRect(logList);
            final first = tester.getRect(find.text(logs.first));
            expect(first.top, closeTo(viewport.top, 0.5));
            expect(viewport.height, lessThan(180));
          }

          if (count == 5000) {
            // Lazy: oldest line is not built.
            expect(find.text(logs.first), findsNothing);
          }

          await tester.tap(find.text(AppStrings.close));
          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
        }
      },
      variant: variant,
    );

    testWidgets(
      'follows single and 50-line uneven bulk arrivals from 7..13 and stays put with 0 px shift when scrolled up at $label',
      (tester) async {
        // Start with 7 long 3-row lines (overflows small/medium dialogs even below 12).
        final initial = List.generate(7, _longErrorLine);
        final c = _makeController(initial);
        addTearDown(c.dispose);
        await _openLogsDialog(tester, c, size);

        _expectVisibleInDialog(tester, find.text(initial.last));

        // Single arrivals crossing 7 -> 13 keep following continuously.
        for (var i = 7; i < 14; i++) {
          final line = _unevenLine(i);
          c
            ..operationLogs.add(line)
            ..notifyListeners();
          await tester.pumpAndSettle();
          _expectVisibleInDialog(tester, find.text(line));
        }

        // Bulk arrival of 50 uneven 1-3 row lines at once still lands flush on newest.
        final bulk = List.generate(50, (i) => _unevenLine(100 + i));
        c
          ..operationLogs.addAll(bulk)
          ..notifyListeners();
        await tester.pumpAndSettle();
        _expectVisibleInDialog(tester, find.text(bulk.last));

        // Following must stay active for the next line after a bulk burst.
        const afterBulk = '[09:45:00] [DEPLOY] after bulk line';
        c
          ..operationLogs.add(afterBulk)
          ..notifyListeners();
        await tester.pumpAndSettle();
        _expectVisibleInDialog(tester, find.text(afterBulk));

        // Scroll up away from the end and record exact screen Y of a visible line.
        final logList = find.descendant(
          of: find.byType(DialogPane),
          matching: find.byType(CustomScrollView),
        );
        await tester.drag(logList, const Offset(0, 320));
        await tester.pumpAndSettle();
        expect(find.text(afterBulk), findsNothing);

        final scrollable = tester.state<ScrollableState>(
          find.descendant(of: logList, matching: find.byType(Scrollable)),
        );
        final pixelsBefore = scrollable.position.pixels;

        // Pick a currently visible log line inside the dialog viewport.
        final viewport = tester.getRect(logList);
        final visibleTexts = find
            .descendant(of: logList, matching: find.byType(Text))
            .evaluate()
            .map((e) => (e.widget as Text).data!)
            .where((text) {
              final r = tester.getRect(find.text(text));
              return r.top >= viewport.top && r.bottom <= viewport.bottom;
            })
            .toList();
        expect(visibleTexts, isNotEmpty);
        final anchorLine = visibleTexts.first;
        final anchorTopBefore = tester.getTopLeft(find.text(anchorLine)).dy;

        // First new line while scrolled up: exact 0.0 px shift (no 8 px jump).
        c
          ..operationLogs.add('[09:46:00] [DEPLOY] hidden first line')
          ..notifyListeners();
        await tester.pumpAndSettle();
        expect(scrollable.position.pixels, pixelsBefore);
        expect(
          tester.getTopLeft(find.text(anchorLine)).dy,
          anchorTopBefore,
          reason: '$label scrolled-up line shifted on first new line',
        );

        // Bulk 50 uneven lines while scrolled up: still 0.0 px shift.
        c
          ..operationLogs.addAll(List.generate(50, (i) => _unevenLine(300 + i)))
          ..notifyListeners();
        await tester.pumpAndSettle();
        expect(scrollable.position.pixels, pixelsBefore);
        expect(
          tester.getTopLeft(find.text(anchorLine)).dy,
          anchorTopBefore,
          reason: '$label scrolled-up line shifted on bulk arrival',
        );

        // Back at the end the next lines are followed again.
        for (var i = 0; i < 20 && scrollable.position.extentAfter > 0; i++) {
          await tester.drag(logList, const Offset(0, -2000));
          await tester.pumpAndSettle();
        }
        _expectVisibleInDialog(tester, find.text(_unevenLine(349)));
        for (final line in ['[09:47:00] back 1', '[09:47:01] back 2']) {
          c
            ..operationLogs.add(line)
            ..notifyListeners();
          await tester.pumpAndSettle();
          _expectVisibleInDialog(tester, find.text(line));
        }

        await tester.tap(find.text(AppStrings.close));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: variant,
    );
  }

  testWidgets(
    'copying several log lines preserves line breaks in oldest-to-newest order',
    (tester) async {
      final logs = [
        '[09:40:01] [INSTALL] first line',
        '[09:40:02] [INSTALL] second line',
        '[09:40:03] [DEPLOY] third line',
      ];
      final c = _makeController(logs);
      addTearDown(c.dispose);
      await _openLogsDialog(tester, c, const Size(900, 680));

      // Append a 4th line while open so selection covers both initial and appended lines.
      const fourth = '[09:40:04] [DEPLOY] fourth line';
      c
        ..operationLogs.add(fourth)
        ..notifyListeners();
      await tester.pumpAndSettle();

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      Future<void> shortcut(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
      }

      await tester.tap(find.text(logs[1]), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      await shortcut(LogicalKeyboardKey.keyA);
      await shortcut(LogicalKeyboardKey.keyC);
      expect(copied, [...logs, fourth].join('\n'));

      // Mouse drag across lines 2 and 3 yields those two lines separated by \n.
      copied = null;
      final secondRect = tester.getRect(find.text(logs[1]));
      final thirdRect = tester.getRect(find.text(logs[2]));
      final gesture = await tester.startGesture(
        Offset(secondRect.left + 2, secondRect.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await gesture.moveTo(Offset(thirdRect.right - 2, thirdRect.center.dy));
      await tester.pump();
      await gesture.up();
      await tester.pump();
      await shortcut(LogicalKeyboardKey.keyC);

      expect(copied, isNotNull);
      expect(copied!.split('\n'), hasLength(2));
      expect(copied, contains('second line'));
      expect(copied, contains('third line'));
      expect(
        copied!.indexOf('second line'),
        lessThan(copied!.indexOf('third line')),
      );

      await tester.tap(find.text(AppStrings.close));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  for (final scale in const [1.0, 1.5, 2.0]) {
    testWidgets(
      'logs fit 320 px and the smallest window at text scale $scale',
      (tester) async {
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        for (final size in const [Size(320, 640), Size(720, 520)]) {
          final logs = List.generate(9, _longErrorLine);
          final c = _makeController(logs);
          addTearDown(c.dispose);
          await _openLogsDialog(tester, c, size);
          final list = find.descendant(
            of: find.byType(DialogPane),
            matching: find.byType(CustomScrollView),
          );
          expect(
            tester.getRect(find.text(logs.last)).bottom,
            closeTo(tester.getRect(list).bottom, 0.5),
          );
          expect(
            tester.getRect(list).bottom,
            lessThan(tester.getRect(find.text(AppStrings.close)).top),
          );
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        }
      },
    );
  }

  testWidgets(
    'LogsPage preserves line breaks when copying several lines',
    (tester) async {
      final logs = [
        '[09:40:01] [INSTALL] first line',
        '[09:40:02] [INSTALL] second line',
        '[09:40:03] [DEPLOY] third line',
      ];
      final c = _makeController(logs);
      addTearDown(c.dispose);
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(900, 680);
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        KeyTaoTheme(
          platform: BridgePlatform.macOs,
          glass: false,
          home: AmbientGround(
            child: LogsPage(controller: c, source: LogSource.operation),
          ),
        ),
      );
      await tester.pumpAndSettle();

      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      Future<void> shortcut(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await tester.pump();
      }

      await tester.tap(find.text(logs[1]), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      await shortcut(LogicalKeyboardKey.keyA);
      await shortcut(LogicalKeyboardKey.keyC);
      expect(copied, logs.join('\n'));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
