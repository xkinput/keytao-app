import 'dart:async';
import 'dart:io' show ProcessResult;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/app/options.dart' show keytaoWordPlatformUrl;
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:keytao/src/ui/features/library/user_words_page.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';
import 'package:keytao/src/ui/components/components.dart';

import 'user_words_live_sync_test.dart' show FakeLiveSyncCore;
import 'words_fixture.dart';

class _PageCore extends FakeLiveSyncCore {
  late final pending = Completer<String>();
  int sessionReads = 0;

  @override
  Future<String> crateApiCoreAccountPendingWords() {
    calls.add('pendingWords');
    return pending.future;
  }

  @override
  Future<AccountUserDto?> crateApiCoreAccountSession() async {
    sessionReads++;
    return account;
  }

  @override
  Future<List<UserWordDto>> crateApiCoreListUserWords({
    required String schemeKey,
  }) async => schemeKey == 'keytao'
      ? List.of(words)
      : const [UserWordDto(id: 0, word: '星猫本地词', code: 'local')];

  @override
  Future<List<UserWordComparisonDto>> crateApiCoreCompareUserWords({
    required String schemeKey,
  }) async => [
    for (final row in await crateApiCoreListUserWords(schemeKey: schemeKey))
      UserWordComparisonDto(
        entry: row,
        status: 'none',
        words: const [],
        codes: const [],
      ),
  ];

  @override
  Future<UserWordMutationDto> crateApiCoreAddUserWord({
    required String schemeKey,
    required String word,
    required String code,
    String? weight,
  }) async {
    words.add(UserWordDto(id: words.length, word: word, code: code));
    return const UserWordMutationDto(alreadyExists: false);
  }
}

void main() {
  late _PageCore core;
  late AppController controller;
  late List<(String, List<String>)> browserOpens;

  setUp(() {
    browserOpens = [];
    core = _PageCore()
      ..packages = const [
        InstalledPackageDto(
          schemeKey: 'keytao',
          active: true,
          hasPackageZip: true,
          source: 'official',
        ),
        InstalledPackageDto(
          schemeKey: 'xmjd',
          active: false,
          hasPackageZip: true,
        ),
      ];
    RustLib.initMock(api: core);
    controller =
        AppController(
            runDesktopOpen: (program, args) async {
              browserOpens.add((program, args));
              return ProcessResult(0, 0, '', '');
            },
            info: const BridgeInfo(
              platform: BridgePlatform.macOs,
              appVersion: 'test',
              userRoot: '/isolated/keytao',
            ),
          )
          ..accountUser = core.account
          ..installedPackages = core.packages;
  });

  tearDown(() {
    controller.dispose();
    RustLib.dispose();
  });

  Future<void> open(WidgetTester tester, String scheme) async {
    useWideWindow(tester);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: BridgePlatform.macOs,
        home: UserWordsPage(controller: controller, schemeKey: scheme),
      ),
    );
    await pumpAWhile(tester);
  }

  Future<void> saveWhileSyncing(WidgetTester tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      quickAddChannel,
      (_) async => throw MissingPluginException(),
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(quickAddChannel, null),
    );
    final add = find.widgetWithText(AppButton, '添加');
    expect(tester.widget<AppButton>(add).onPress, isNotNull);
    await tester.tap(add);
    await pumpAWhile(tester);
    final fields = find.byType(EditableText);
    await tester.enterText(fields.at(1), '新词');
    await tester.enterText(fields.at(2), 'new');
    await tester.tap(find.text('添加并部署'));
    await pumpAWhile(tester);
    expect(core.words.single.word, '新词');
    expect(core.calls, contains('deployActivePackage'));
    expect(find.text('新词'), findsOneWidget);
  }

  testWidgets(
    'non-KeyTao and signed-out sessions use only the local dictionary',
    (tester) async {
      controller.scheduleUserDictionaryPull();
      await open(tester, 'xmjd');
      controller.scheduleUserDictionaryPull();
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('星猫本地词'), findsOneWidget);
      final wordPlatform = find.bySemanticsLabel('打开加词平台');
      expect(wordPlatform, findsNothing);
      expect(core.calls, isEmpty);
      expect(core.sessionReads, 0);

      controller.accountUser = null;
      await pick(tester, '方案', '键道6');
      await pumpAWhile(tester);
      await tester.tap(wordPlatform);
      await tester.pumpAndSettle(const Duration(milliseconds: 120));
      expect(browserOpens.single.$1, 'open');
      expect(browserOpens.single.$2, [keytaoWordPlatformUrl]);
      expect(core.calls, isEmpty);
      expect(core.sessionReads, 0);
    },
  );

  testWidgets(
    'adding succeeds during automatic sync and a stale pending response stays on its scheme',
    (tester) async {
      final sync = core.syncGate = Completer<void>();
      await open(tester, 'keytao');
      expect(core.calls, contains('dictionarySync'));
      await saveWhileSyncing(tester);

      sync.complete();
      await pumpAWhile(tester);
      expect(core.calls, contains('pendingWords'));
      final add = find.widgetWithText(AppButton, '添加');
      expect(tester.widget<AppButton>(add).onPress, isNotNull);
      final accountReads = core.sessionReads;
      await pick(
        tester,
        '方案',
        controller.packageDisplayName('xmjd'),
      );
      await pumpAWhile(tester);
      expect(find.text('星猫本地词'), findsOneWidget);
      core.pending.completeError(StateError('old remote response'));
      await pumpAWhile(tester);
      expect(find.textContaining('old remote response'), findsNothing);
      expect(core.sessionReads, accountReads);
      controller.onPause();
      await tester.pump(const Duration(minutes: 1));
    },
  );

  testWidgets(
    'manual dictionary sync permits local saves and switching schemes',
    (tester) async {
      core.pending.complete('[]');
      await open(tester, 'keytao');
      final sync = core.syncGate = Completer<void>();
      await tester.tap(find.text('同步'));
      await pumpAWhile(tester);
      expect(find.text('同步中…'), findsOneWidget);
      await saveWhileSyncing(tester);
      await pick(
        tester,
        '方案',
        controller.packageDisplayName('xmjd'),
      );
      await pumpAWhile(tester);
      core.syncFailure = 'old sync failed';
      sync.complete();
      await pumpAWhile(tester);
      expect(find.textContaining('old sync failed'), findsNothing);
      expect(find.text('星猫本地词'), findsOneWidget);
      controller.onPause();
      await tester.pump(const Duration(minutes: 1));
    },
  );
}
