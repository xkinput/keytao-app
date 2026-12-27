import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/about/licences.dart';
import 'package:keytao/src/ui/features/about/logs_page.dart';
import 'package:keytao/src/ui/theme.dart';

import 'view_fixture.dart';

class _LogsController extends ViewController {
  _LogsController(super.platform);
  final calls = <String>[];

  @override
  Future<bool> saveLogSettings(bool enabled, RuntimeLogLevelDto level) async {
    calls.add('save $enabled ${level.name}');
    final old = logSettings!;
    logSettings = RuntimeLogSettingsDto(
      enabled: enabled,
      level: level,
      logDir: old.logDir,
      files: old.files,
      fileCount: old.fileCount,
      totalBytes: old.totalBytes,
    );
    notifyListeners();
    return true;
  }

  @override
  Future<bool> clearLogs() async {
    calls.add('clear');
    runtimeLog = const DebugLogFileDto(lines: [], truncated: false);
    notifyListeners();
    return true;
  }

  @override
  Future<bool> shareLogs() async {
    calls.add('share');
    return true;
  }

  @override
  Future<bool> openLogDirectory() async {
    calls.add('directory');
    return true;
  }
}

Future<void> _show(
  WidgetTester tester,
  BridgePlatform platform,
  Size size,
  Widget page,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(KeyTaoTheme(platform: platform, home: page));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  test('a package shows the licence that its text is', () {
    const bsd = 'Redistribution and use in source and binary forms, with or';
    for (final (text, name) in [
      ('Apache License Version 2.0', 'Apache-2.0'),
      ('Mozilla Public License Version 2.0', 'MPL-2.0'),
      ('Permission is hereby granted, free\n  of charge, to any', 'MIT'),
      ('$bsd without. Neither the name of', 'BSD-3-Clause'),
      ('$bsd without modification.', 'BSD-2-Clause'),
      ('All rights reserved.', null),
    ]) {
      expect(licenceKind(text), name, reason: text);
    }
  });

  Future<_LogsController> logs(
    WidgetTester tester,
    BridgePlatform platform,
    Size size,
  ) async {
    final controller = _LogsController(platform);
    addTearDown(controller.dispose);
    await _show(
      tester,
      platform,
      size,
      ListenableBuilder(
        listenable: controller,
        builder: (_, _) =>
            LogsPage(controller: controller, source: LogSource.operation),
      ),
    );
    return controller;
  }

  testWidgets('every log has its own lines and actions', (tester) async {
    final controller = await logs(
      tester,
      BridgePlatform.macOs,
      const Size(1200, 900),
    );
    final clear = find.bySemanticsLabel('清空');
    for (final (source, line, refresh, trash) in [
      ('操作', '[14:21:05] [DEPLOY] 部署完成', false, false),
      ('运行', '2026-09-28 14:21:05 [INFO] 部署完成', true, true),
      ('输入法', '[INFO] KeyTao input method ready', true, false),
      ('界面', '[INFO] Settings loaded', true, false),
    ]) {
      await _tap(tester, find.bySemanticsLabel(source));
      expect(find.text(line), findsOneWidget, reason: source);
      expect(
        find.bySemanticsLabel('刷新'),
        refresh ? findsOneWidget : findsNothing,
        reason: source,
      );
      // The core can clear nothing but the runtime log.
      expect(clear, trash ? findsOneWidget : findsNothing, reason: source);
    }

    await _tap(tester, find.bySemanticsLabel('运行'));
    await tester.tap(clear);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(AppButton, '取消'));
    await tester.pumpAndSettle();
    expect(controller.calls, isEmpty);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(AppButton, '清空'));
    await tester.pumpAndSettle();
    expect(controller.calls, ['clear']);
    expect(find.text('暂无日志'), findsOneWidget);
    expect(controller.operationLogs, isNotEmpty);
  });

  testWidgets('the path can be copied while the logs are read', (tester) async {
    final controller = await logs(
      tester,
      BridgePlatform.macOs,
      const Size(1200, 900),
    );
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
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
    controller
      ..logsLoading = true
      ..notifyListeners();
    await tester.pump();
    final copy = find.bySemanticsLabel('复制路径');
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pump();
    expect(copied, controller.logDirectory);
    expect(controller.logsLoading, isTrue);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('the level belongs to a running log', (tester) async {
    final controller = await logs(
      tester,
      BridgePlatform.android,
      const Size(390, 900),
    );
    await _tap(tester, find.bySemanticsLabel('运行'));
    await _tap(tester, find.bySemanticsLabel('分享'));
    await _tap(tester, find.bySemanticsLabel(logLevels.values.last));
    final toggle = find.byType(AppSwitch);
    await _tap(tester, toggle);
    expect(controller.calls, [
      'share',
      'save true ${logLevels.keys.last.name}',
      'save false ${logLevels.keys.last.name}',
    ]);
    expect(
      tester
          .widget<Segmented<RuntimeLogLevelDto>>(
            find.byType(Segmented<RuntimeLogLevelDto>),
          )
          .onChanged,
      isNull,
    );
    // Phones keep the folder to themselves.
    expect(find.bySemanticsLabel('打开日志目录'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('a licence loses only the line breaks inside its paragraphs', () {
    const name = 'Copyright (c) 2014, RIME Developers';
    const line = 'Redistributions of source code must retain the above';
    expect(
      reflowLicence(
        '${' ' * 20}$name\r\nAll rights reserved.\r\n\r\n'
        '  * $line\r\n    copyright notice.\r\n  * $line\r\n    notice.\r\n',
      ),
      '$name\nAll rights reserved.\n\n'
      '  * $line copyright notice.\n  * $line notice.',
    );
  });

  testWidgets('every shipped licence can be read', (tester) async {
    late BuildContext context;
    await _show(
      tester,
      BridgePlatform.ios,
      const Size(390, 844),
      Builder(
        builder: (inner) {
          context = inner;
          return const SizedBox.expand();
        },
      ),
    );
    for (final (name, _, load) in bundledLicences) {
      rootBundle.clear();
      final parts = await tester.runAsync(load);
      expect(parts, isNotEmpty, reason: name);
      expect(
        parts!.map((part) => part.text.trim()),
        everyElement(isNotEmpty),
        reason: name,
      );
      showLicence(context, name, SynchronousFuture(parts));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(DialogPane, name), findsOneWidget);
      await tester.tap(find.widgetWithText(AppButton, '关闭'));
      await tester.pumpAndSettle();
      expect(find.byType(DialogPane), findsNothing);
      expect(tester.takeException(), isNull, reason: name);
    }
  });

  for (final (width, wide) in [(390.0, false), (1200.0, true)]) {
    testWidgets('all licences at $width', (tester) async {
      LicenseRegistry.reset();
      addTearDown(LicenseRegistry.reset);
      LicenseRegistry.addLicense(
        () => Stream.fromIterable(const [
          LicenseEntryWithLineBreaks(['zebra', 'alpha'], 'shared text'),
          LicenseEntryWithLineBreaks(['alpha'], 'text of alpha'),
        ]),
      );
      await _show(
        tester,
        wide ? BridgePlatform.macOs : BridgePlatform.ios,
        Size(width, 844),
        const LicencesPage(),
      );
      final alpha = find.text('alpha'), zebra = find.text('zebra');
      expect(
        tester.getTopLeft(alpha.first).dy,
        lessThan(tester.getTopLeft(zebra.first).dy),
      );
      Finder body(String text) => find.textContaining(text, findRichText: true);
      // Side by side the first one is open, on a phone none.
      expect(body('text of alpha'), wide ? findsOneWidget : findsNothing);
      await tester.tap(zebra);
      await tester.pumpAndSettle();
      expect(body('shared text'), findsOneWidget);
      expect(body('text of alpha'), findsNothing);
      expect(find.byType(DialogPane), wide ? findsNothing : findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
